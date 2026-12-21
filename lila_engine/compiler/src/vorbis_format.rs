//! Slice 14c-1: Ogg container + Vorbis header parser for the bake side
//! (`lilac forge ogg --info <file>`).
//!
//! Container: sequential Ogg page scan over the entire file, standard Ogg
//! CRC32 (polynomial 0x04c11db7, initial 0) on every page, stream serial
//! binding, lacing segments joined into packets across pages and mid-page.
//!
//! Vorbis: identification (version 0, channels 1/2, rate 48000/44100),
//! comment (vendor length and count skipped safely), and setup (codebooks
//! ordered/unordered, time domain placeholder, floor 1, residues 0/1/2,
//! mappings, modes, framing bit). The parsed header is stored in a fixed-size
//! struct with these stated caps, each with its own named error:
//!   64 codebooks, 4 floors, 8 residues, 8 mappings, 64 modes.
//!
//! No PCM decode lives here; Slice 14c-2 adds that.

use std::fmt::Write as _;

pub const E_OGG_BAD_FILE: &str = "E_OGG_BAD_FILE";
pub const E_OGG_BAD_CAPTURE: &str = "E_OGG_BAD_CAPTURE";
pub const E_OGG_BAD_VERSION: &str = "E_OGG_BAD_VERSION";
pub const E_OGG_BAD_SERIAL: &str = "E_OGG_BAD_SERIAL";
pub const E_OGG_TRUNCATED: &str = "E_OGG_TRUNCATED";
pub const E_OGG_BAD_CRC: &str = "E_OGG_BAD_CRC";
pub const E_OGG_BAD_CONTINUATION: &str = "E_OGG_BAD_CONTINUATION";
pub const E_OGG_PACKET_CAP: &str = "E_OGG_PACKET_CAP";

pub const E_VORBIS_BAD_HEADER: &str = "E_VORBIS_BAD_HEADER";
pub const E_VORBIS_BAD_VERSION: &str = "E_VORBIS_BAD_VERSION";
pub const E_VORBIS_BAD_CHANNELS: &str = "E_VORBIS_BAD_CHANNELS";
pub const E_VORBIS_BAD_RATE: &str = "E_VORBIS_BAD_RATE";
pub const E_VORBIS_BAD_BLOCKSIZE: &str = "E_VORBIS_BAD_BLOCKSIZE";
pub const E_VORBIS_BAD_FRAMING: &str = "E_VORBIS_BAD_FRAMING";
pub const E_VORBIS_BAD_COMMENT: &str = "E_VORBIS_BAD_COMMENT";
pub const E_VORBIS_BAD_SETUP: &str = "E_VORBIS_BAD_SETUP";
pub const E_VORBIS_BAD_CODEBOOK: &str = "E_VORBIS_BAD_CODEBOOK";
pub const E_VORBIS_CAP_CODEBOOKS: &str = "E_VORBIS_CAP_CODEBOOKS";
pub const E_VORBIS_CAP_FLOORS: &str = "E_VORBIS_CAP_FLOORS";
pub const E_VORBIS_CAP_RESIDUES: &str = "E_VORBIS_CAP_RESIDUES";
pub const E_VORBIS_CAP_MAPPINGS: &str = "E_VORBIS_CAP_MAPPINGS";
pub const E_VORBIS_CAP_MODES: &str = "E_VORBIS_CAP_MODES";
pub const E_VORBIS_FLOOR_TYPE: &str = "E_VORBIS_FLOOR_TYPE";
pub const E_VORBIS_RESIDUE_TYPE: &str = "E_VORBIS_RESIDUE_TYPE";
pub const E_VORBIS_MAPPING_TYPE: &str = "E_VORBIS_MAPPING_TYPE";

pub const OGG_CRC_POLY: u32 = 0x04c1_1db7;
pub const MAX_OGG_PACKET: usize = 1 << 20;

pub const MAX_CODEBOOKS: usize = 64;
pub const MAX_FLOORS: usize = 4;
pub const MAX_RESIDUES: usize = 8;
pub const MAX_MAPPINGS: usize = 8;
pub const MAX_MODES: usize = 64;

#[derive(Debug, Clone)]
pub struct VorbisError {
    pub code: &'static str,
    pub msg: String,
}

impl VorbisError {
    pub fn render(&self) -> String {
        format!("error[{}]: {}", self.code, self.msg)
    }
}

fn err(code: &'static str, msg: impl Into<String>) -> VorbisError {
    VorbisError { code, msg: msg.into() }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Codebook {
    pub dimensions: u32,
    pub entries: u32,
    pub ordered: bool,
    pub sparse: bool,
    pub lookup_type: u8,
    pub min_value_raw: u32,
    pub delta_value_raw: u32,
    pub value_bits: u8,
    pub sequence_p: bool,
    pub lookup_values: u32,
}

impl Codebook {
    const EMPTY: Self = Self {
        dimensions: 0,
        entries: 0,
        ordered: false,
        sparse: false,
        lookup_type: 0,
        min_value_raw: 0,
        delta_value_raw: 0,
        value_bits: 0,
        sequence_p: false,
        lookup_values: 0,
    };
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Floor {
    pub kind: u16,
    pub partitions: u32,
    pub classes: u32,
    pub multiplier: u8,
    pub rangebits: u8,
    pub x_count: u32,
}

impl Floor {
    const EMPTY: Self = Self { kind: 0, partitions: 0, classes: 0, multiplier: 0, rangebits: 0, x_count: 0 };
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Residue {
    pub kind: u16,
    pub begin: u32,
    pub end: u32,
    pub partition_size: u32,
    pub classifications: u32,
    pub classbook: u8,
}

impl Residue {
    const EMPTY: Self = Self {
        kind: 0,
        begin: 0,
        end: 0,
        partition_size: 0,
        classifications: 0,
        classbook: 0,
    };
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Mapping {
    pub kind: u16,
    pub submaps: u32,
    pub coupling_steps: u32,
    pub mux: [u8; 2],
    pub submap_floor: [u8; 16],
    pub submap_residue: [u8; 16],
}

impl Mapping {
    const EMPTY: Self = Self {
        kind: 0,
        submaps: 0,
        coupling_steps: 0,
        mux: [0; 2],
        submap_floor: [0; 16],
        submap_residue: [0; 16],
    };
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Mode {
    pub blockflag: bool,
    pub mapping: u8,
}

impl Mode {
    const EMPTY: Self = Self { blockflag: false, mapping: 0 };
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VorbisHeader {
    pub channels: u8,
    pub sample_rate: u32,
    pub blocksize_0: u32,
    pub blocksize_1: u32,
    pub vendor_len: u32,
    pub comment_count: u32,
    pub codebook_count: usize,
    pub codebooks: [Codebook; MAX_CODEBOOKS],
    pub floor_count: usize,
    pub floors: [Floor; MAX_FLOORS],
    pub residue_count: usize,
    pub residues: [Residue; MAX_RESIDUES],
    pub mapping_count: usize,
    pub mappings: [Mapping; MAX_MAPPINGS],
    pub mode_count: usize,
    pub modes: [Mode; MAX_MODES],
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedOgg {
    pub serial: u32,
    pub page_count: usize,
    pub packet_count: usize,
    pub header: VorbisHeader,
}

impl ParsedOgg {
    /// Plain lines checked by `scripts/test_ogg_parse.sh`.
    pub fn info_lines(&self) -> String {
        let mut s = String::new();
        let _ = writeln!(s, "channels={}", self.header.channels);
        let _ = writeln!(s, "sample_rate={}", self.header.sample_rate);
        let _ = writeln!(s, "codebooks={}", self.header.codebook_count);
        s.push_str("floor_types=");
        for i in 0..self.header.floor_count {
            if i != 0 {
                s.push(',');
            }
            let _ = write!(s, "{}", self.header.floors[i].kind);
        }
        s.push('\n');
        s.push_str("residue_types=");
        for i in 0..self.header.residue_count {
            if i != 0 {
                s.push(',');
            }
            let _ = write!(s, "{}", self.header.residues[i].kind);
        }
        s.push('\n');
        let _ = writeln!(s, "mode_count={}", self.header.mode_count);
        s
    }
}

fn le16(b: &[u8], o: usize) -> u16 {
    u16::from_le_bytes([b[o], b[o + 1]])
}

fn le32(b: &[u8], o: usize) -> u32 {
    u32::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]])
}

fn le64(b: &[u8], o: usize) -> u64 {
    let mut v = 0u64;
    for i in 0..8 {
        v |= (b[o + i] as u64) << (8 * i);
    }
    v
}

/// Standard Ogg CRC32 over a full page, with the checksum field zeroed.
pub fn ogg_crc32(page: &[u8]) -> u32 {
    let mut crc: u32 = 0;
    for (i, &raw) in page.iter().enumerate() {
        let b: u8 = if (22..26).contains(&i) { 0 } else { raw };
        crc ^= (b as u32) << 24;
        for _ in 0..8 {
            crc = if (crc & 0x8000_0000) != 0 {
                (crc << 1) ^ OGG_CRC_POLY
            } else {
                crc << 1
            };
        }
    }
    crc
}

struct OggScan {
    serial: u32,
    page_count: usize,
    packet_count: usize,
    headers: Vec<Vec<u8>>,
}

fn scan_ogg(bytes: &[u8], want_headers: usize) -> Result<OggScan, VorbisError> {
    let mut pos = 0usize;
    let mut serial: Option<u32> = None;
    let mut pages = 0usize;
    let mut packets = 0usize;
    let mut expect_cont = false;
    let mut cur: Vec<u8> = Vec::new();
    let mut headers: Vec<Vec<u8>> = Vec::new();

    while pos < bytes.len() {
        let start = pos;
        if bytes.len() - start < 27 {
            return Err(err(E_OGG_TRUNCATED, "page header shorter than 27 bytes"));
        }
        if &bytes[start..start + 4] != b"OggS" {
            return Err(err(E_OGG_BAD_CAPTURE, format!("page at byte {} does not start with OggS", start)));
        }
        if bytes[start + 4] != 0 {
            return Err(err(E_OGG_BAD_VERSION, format!("Ogg version {} unsupported (must be 0)", bytes[start + 4])));
        }
        let page_segments = bytes[start + 26] as usize;
        let header_end = start + 27 + page_segments;
        if header_end > bytes.len() {
            return Err(err(E_OGG_TRUNCATED, format!("page at byte {} ends inside segment table", start)));
        }
        let segments = &bytes[start + 27..header_end];
        let mut body_len = 0usize;
        for &s in segments {
            body_len += s as usize;
        }
        let total = header_end + body_len;
        if total > bytes.len() {
            return Err(err(
                E_OGG_TRUNCATED,
                format!("page at byte {} needs {} bytes, file has {}", start, total - start, bytes.len() - start),
            ));
        }
        let page = &bytes[start..total];
        let stored_crc = le32(page, 22);
        let calc_crc = ogg_crc32(page);
        if calc_crc != stored_crc {
            return Err(err(
                E_OGG_BAD_CRC,
                format!("page at byte {} CRC {:08x} != stored {:08x}", start, calc_crc, stored_crc),
            ));
        }
        let page_serial = le32(page, 14);
        match serial {
            None => serial = Some(page_serial),
            Some(expected) if expected != page_serial => {
                return Err(err(
                    E_OGG_BAD_SERIAL,
                    format!("page at byte {} serial {} != stream serial {}", start, page_serial, expected),
                ));
            }
            Some(_) => {}
        }
        let header_type = page[5];
        let continued = (header_type & 1) != 0;
        if continued != expect_cont {
            return Err(err(
                E_OGG_BAD_CONTINUATION,
                format!("page at byte {} continued flag {} but expected {}", start, continued, expect_cont),
            ));
        }
        let _granule = le64(page, 6);
        let _sequence = le32(page, 18);

        let body = &page[27 + page_segments..];
        let mut boff = 0usize;
        for &s in segments {
            let n = s as usize;
            if cur.len() + n > MAX_OGG_PACKET {
                return Err(err(E_OGG_PACKET_CAP, format!("packet exceeds {} bytes", MAX_OGG_PACKET)));
            }
            cur.extend_from_slice(&body[boff..boff + n]);
            boff += n;
            if n < 255 {
                packets += 1;
                if headers.len() < want_headers {
                    headers.push(cur.clone());
                }
                cur.clear();
            }
        }
        expect_cont = match segments.last() {
            Some(&last) => last == 255,
            None => expect_cont,
        };
        pages += 1;
        pos = total;
    }
    if expect_cont {
        return Err(err(E_OGG_TRUNCATED, "stream ends inside a continued packet"));
    }
    let serial = serial.ok_or_else(|| err(E_OGG_TRUNCATED, "no Ogg pages in file"))?;
    Ok(OggScan { serial, page_count: pages, packet_count: packets, headers })
}

struct BitReader<'a> {
    data: &'a [u8],
    bit: usize,
}

impl<'a> BitReader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, bit: 0 }
    }

    fn bits_left(&self) -> usize {
        self.data.len() * 8 - self.bit
    }

    fn read(&mut self, n: u32) -> Result<u32, VorbisError> {
        if n == 0 {
            return Ok(0);
        }
        if n > 32 {
            return Err(err(E_VORBIS_BAD_SETUP, "bit read wider than 32 bits"));
        }
        let n = n as usize;
        if self.bit.checked_add(n).map_or(true, |end| end > self.data.len() * 8) {
            return Err(err(E_VORBIS_BAD_SETUP, "setup header ends inside a field"));
        }
        let mut v: u32 = 0;
        for i in 0..n {
            let at = self.bit + i;
            let byte = self.data[at / 8];
            let bit = ((byte >> (at % 8)) & 1) as u32;
            v |= bit << i;
        }
        self.bit += n;
        Ok(v)
    }

    fn read1(&mut self) -> Result<bool, VorbisError> {
        Ok(self.read(1)? != 0)
    }

    /// Skip `n` bits.
    fn skip(&mut self, n: usize) -> Result<(), VorbisError> {
        if self.bit.checked_add(n).map_or(true, |end| end > self.data.len() * 8) {
            return Err(err(E_VORBIS_BAD_SETUP, "setup header ends inside lookup table"));
        }
        self.bit += n;
        Ok(())
    }
}

fn ilog(x: u32) -> u32 {
    if x == 0 {
        0
    } else {
        32 - x.leading_zeros()
    }
}

fn pow_le(base: u64, exp: u32, limit: u64) -> bool {
    let mut p: u64 = 1;
    for _ in 0..exp {
        p = p.saturating_mul(base);
        if p > limit {
            return false;
        }
    }
    true
}

fn lookup1_values(entries: u32, dim: u32) -> u32 {
    if entries == 0 || dim == 0 {
        return 0;
    }
    if dim == 1 {
        return entries;
    }
    let limit = entries as u64;
    let mut lo: u64 = 1;
    let mut hi: u64 = entries.min(1 << 24) as u64;
    while lo < hi {
        let mid = lo + (hi - lo + 1) / 2;
        if pow_le(mid, dim, limit) {
            lo = mid;
        } else {
            hi = mid - 1;
        }
    }
    lo as u32
}

fn parse_codebook(r: &mut BitReader<'_>) -> Result<Codebook, VorbisError> {
    let sync = r.read(24)?;
    if sync != 0x56_4342 {
        return Err(err(E_VORBIS_BAD_CODEBOOK, format!("codebook sync 0x{:06x} != 0x564342", sync)));
    }
    let dimensions = r.read(16)?;
    let entries = r.read(24)?;
    if dimensions == 0 || entries == 0 {
        return Err(err(E_VORBIS_BAD_CODEBOOK, "codebook has zero dimensions or zero entries"));
    }
    let ordered = r.read1()?;
    let mut sparse = false;
    if !ordered {
        sparse = r.read1()?;
        if entries as usize > r.bits_left() {
            return Err(err(E_VORBIS_BAD_SETUP, "codebook entries exceed remaining setup bits"));
        }
        for _ in 0..entries {
            let present = if sparse { r.read1()? } else { true };
            if present {
                let _len = r.read(5)? + 1;
            }
        }
    } else {
        let mut current_entry = 0u32;
        let mut current_length = r.read(5)? + 1;
        while current_entry < entries {
            let number = r.read(ilog(entries - current_entry))?;
            let end = current_entry
                .checked_add(number)
                .ok_or_else(|| err(E_VORBIS_BAD_CODEBOOK, "ordered codebook run overflow"))?;
            if end > entries {
                return Err(err(E_VORBIS_BAD_CODEBOOK, "ordered codebook run past entries"));
            }
            current_entry = end;
            current_length += 1;
            if current_length > 32 && current_entry < entries {
                return Err(err(E_VORBIS_BAD_CODEBOOK, "ordered codebook length above 32"));
            }
        }
    }
    let lookup_type = r.read(4)?;
    if lookup_type > 2 {
        return Err(err(E_VORBIS_BAD_CODEBOOK, format!("codebook lookup type {} unsupported", lookup_type)));
    }
    let mut min_value_raw = 0u32;
    let mut delta_value_raw = 0u32;
    let mut value_bits = 0u8;
    let mut sequence_p = false;
    let mut lookup_values = 0u32;
    if lookup_type != 0 {
        min_value_raw = r.read(32)?;
        delta_value_raw = r.read(32)?;
        value_bits = (r.read(4)? + 1) as u8;
        sequence_p = r.read1()?;
        lookup_values = if lookup_type == 1 {
            lookup1_values(entries, dimensions)
        } else {
            entries
                .checked_mul(dimensions)
                .ok_or_else(|| err(E_VORBIS_BAD_CODEBOOK, "codebook lookup size overflow"))?
        };
        let bits = (lookup_values as u64)
            .checked_mul(value_bits as u64)
            .ok_or_else(|| err(E_VORBIS_BAD_SETUP, "lookup bit count overflow"))?;
        let bits_usize = usize::try_from(bits)
            .map_err(|_| err(E_VORBIS_BAD_SETUP, "lookup bit count overflow"))?;
        r.skip(bits_usize)?;
    }
    Ok(Codebook {
        dimensions,
        entries,
        ordered,
        sparse,
        lookup_type: lookup_type as u8,
        min_value_raw,
        delta_value_raw,
        value_bits,
        sequence_p,
        lookup_values,
    })
}

fn parse_identification(packet: &[u8]) -> Result<(u8, u32, u32, u32), VorbisError> {
    if packet.len() < 30 || packet[0] != 1 || &packet[1..7] != b"vorbis" {
        return Err(err(E_VORBIS_BAD_HEADER, "identification header is missing type 1 + vorbis tag or shorter than 30 bytes"));
    }
    let mut r = BitReader::new(&packet[7..]);
    let version = r.read(32)?;
    if version != 0 {
        return Err(err(E_VORBIS_BAD_VERSION, format!("Vorbis version {} unsupported (must be 0)", version)));
    }
    let channels = r.read(8)? as u8;
    if channels != 1 && channels != 2 {
        return Err(err(E_VORBIS_BAD_CHANNELS, format!("Vorbis channels {} unsupported (must be 1 or 2)", channels)));
    }
    let sample_rate = r.read(32)?;
    if sample_rate != 48_000 && sample_rate != 44_100 {
        return Err(err(
            E_VORBIS_BAD_RATE,
            format!("Vorbis sample rate {} unsupported (must be 48000 or 44100)", sample_rate),
        ));
    }
    let _bitrate_max = r.read(32)?;
    let _bitrate_nom = r.read(32)?;
    let _bitrate_min = r.read(32)?;
    let e0 = r.read(4)?;
    let e1 = r.read(4)?;
    if !(6..=13).contains(&e0) || !(6..=13).contains(&e1) || e0 > e1 {
        return Err(err(
            E_VORBIS_BAD_BLOCKSIZE,
            format!("Vorbis block size exponents ({}, {}) invalid", e0, e1),
        ));
    }
    if !r.read1()? {
        return Err(err(E_VORBIS_BAD_FRAMING, "identification header framing bit is not set"));
    }
    Ok((channels, sample_rate, 1 << e0, 1 << e1))
}

fn parse_comment(packet: &[u8]) -> Result<(u32, u32), VorbisError> {
    if packet.len() < 7 || packet[0] != 3 || &packet[1..7] != b"vorbis" {
        return Err(err(E_VORBIS_BAD_HEADER, "comment header is missing type 3 + vorbis tag"));
    }
    let mut at = 7usize;
    let take_u32 = |at: &mut usize| -> Result<u32, VorbisError> {
        if *at + 4 > packet.len() {
            return Err(err(E_VORBIS_BAD_COMMENT, "comment header ends inside a length field"));
        }
        let v = le32(packet, *at);
        *at += 4;
        Ok(v)
    };
    let vendor_len = take_u32(&mut at)?;
    let vl = vendor_len as usize;
    if vl > packet.len() - at {
        return Err(err(E_VORBIS_BAD_COMMENT, format!("vendor length {} runs past packet end", vendor_len)));
    }
    at += vl;
    let count = take_u32(&mut at)?;
    let remaining = packet.len() - at;
    if count as usize > remaining / 4 {
        return Err(err(E_VORBIS_BAD_COMMENT, format!("comment count {} cannot fit in packet", count)));
    }
    for _ in 0..count {
        let len = take_u32(&mut at)? as usize;
        if len > packet.len() - at {
            return Err(err(E_VORBIS_BAD_COMMENT, "comment string runs past packet end"));
        }
        at += len;
    }
    if at >= packet.len() {
        return Err(err(E_VORBIS_BAD_COMMENT, "comment header has no framing bit"));
    }
    if (packet[at] & 1) == 0 {
        return Err(err(E_VORBIS_BAD_FRAMING, "comment header framing bit is not set"));
    }
    Ok((vendor_len, count))
}

fn parse_setup(packet: &[u8], channels: u8) -> Result<VorbisHeader, VorbisError> {
    if packet.len() < 7 || packet[0] != 5 || &packet[1..7] != b"vorbis" {
        return Err(err(E_VORBIS_BAD_HEADER, "setup header is missing type 5 + vorbis tag"));
    }
    let mut r = BitReader::new(&packet[7..]);
    let mut header = VorbisHeader {
        channels: 0,
        sample_rate: 0,
        blocksize_0: 0,
        blocksize_1: 0,
        vendor_len: 0,
        comment_count: 0,
        codebook_count: 0,
        codebooks: [Codebook::EMPTY; MAX_CODEBOOKS],
        floor_count: 0,
        floors: [Floor::EMPTY; MAX_FLOORS],
        residue_count: 0,
        residues: [Residue::EMPTY; MAX_RESIDUES],
        mapping_count: 0,
        mappings: [Mapping::EMPTY; MAX_MAPPINGS],
        mode_count: 0,
        modes: [Mode::EMPTY; MAX_MODES],
    };

    // Codebooks.
    let codebook_count = r.read(8)? as usize + 1;
    if codebook_count > MAX_CODEBOOKS {
        return Err(err(
            E_VORBIS_CAP_CODEBOOKS,
            format!("codebook count {} exceeds cap {}", codebook_count, MAX_CODEBOOKS),
        ));
    }
    header.codebook_count = codebook_count;
    for i in 0..codebook_count {
        header.codebooks[i] = parse_codebook(&mut r)?;
    }

    // Time domain transforms (placeholders, must be zero in Vorbis I).
    let time_count = r.read(6)? + 1;
    for _ in 0..time_count {
        if r.read(16)? != 0 {
            return Err(err(E_VORBIS_BAD_SETUP, "time domain transform placeholder is nonzero"));
        }
    }

    // Floors (Vorbis floor 1 only).
    let floor_count = r.read(6)? as usize + 1;
    if floor_count > MAX_FLOORS {
        return Err(err(
            E_VORBIS_CAP_FLOORS,
            format!("floor count {} exceeds cap {}", floor_count, MAX_FLOORS),
        ));
    }
    header.floor_count = floor_count;
    for i in 0..floor_count {
        let kind = r.read(16)? as u16;
        if kind != 1 {
            return Err(err(E_VORBIS_FLOOR_TYPE, format!("Vorbis floor type {} unsupported (only floor 1)", kind)));
        }
        let partitions = r.read(5)?;
        let mut partition_classes = [0u8; 32];
        let mut max_class: i32 = -1;
        for p in 0..partitions as usize {
            let c = r.read(4)? as u8;
            partition_classes[p] = c;
            if c as i32 > max_class {
                max_class = c as i32;
            }
        }
        let classes = (max_class + 1).max(0) as usize;
        let mut class_dimensions = [0u8; 16];
        for c in 0..classes {
            let dim = r.read(3)? + 1;
            class_dimensions[c] = dim as u8;
            let subclasses = r.read(2)?;
            if subclasses != 0 {
                let masterbook = r.read(8)? as usize;
                if masterbook >= codebook_count {
                    return Err(err(E_VORBIS_BAD_SETUP, "floor masterbook index out of range"));
                }
            }
            for _ in 0..(1u32 << subclasses) {
                let raw = r.read(8)?;
                if raw != 0 && (raw - 1) as usize >= codebook_count {
                    return Err(err(E_VORBIS_BAD_SETUP, "floor subclass book index out of range"));
                }
            }
        }
        let multiplier = (r.read(2)? + 1) as u8;
        let rangebits = r.read(4)? as u8;
        let mut x_count = 2u32;
        for p in 0..partitions as usize {
            let c = partition_classes[p] as usize;
            let dim = class_dimensions[c] as u32;
            for _ in 0..dim {
                let _x = r.read(rangebits as u32)?;
                x_count += 1;
            }
        }
        header.floors[i] = Floor {
            kind,
            partitions,
            classes: classes as u32,
            multiplier,
            rangebits,
            x_count,
        };
    }

    // Residues (types 0, 1, 2; shared header layout).
    let residue_count = r.read(6)? as usize + 1;
    if residue_count > MAX_RESIDUES {
        return Err(err(
            E_VORBIS_CAP_RESIDUES,
            format!("residue count {} exceeds cap {}", residue_count, MAX_RESIDUES),
        ));
    }
    header.residue_count = residue_count;
    for i in 0..residue_count {
        let kind = r.read(16)? as u16;
        if kind > 2 {
            return Err(err(E_VORBIS_RESIDUE_TYPE, format!("Vorbis residue type {} unsupported (only 0/1/2)", kind)));
        }
        let begin = r.read(24)?;
        let end = r.read(24)?;
        let partition_size = r.read(24)? + 1;
        let classifications = r.read(6)? + 1;
        let classbook = r.read(8)? as u8;
        if classbook as usize >= codebook_count {
            return Err(err(E_VORBIS_BAD_SETUP, "residue classbook index out of range"));
        }
        let mut cascade = [0u32; 64];
        for c in 0..classifications as usize {
            let low = r.read(3)?;
            let flag = r.read1()?;
            let high = if flag { r.read(5)? } else { 0 };
            cascade[c] = high * 8 + low;
        }
        for c in 0..classifications as usize {
            for j in 0..8u32 {
                if (cascade[c] & (1 << j)) != 0 {
                    let book = r.read(8)? as usize;
                    if book >= codebook_count {
                        return Err(err(E_VORBIS_BAD_SETUP, "residue book index out of range"));
                    }
                }
            }
        }
        header.residues[i] = Residue { kind, begin, end, partition_size, classifications, classbook };
    }

    // Mappings.
    let mapping_count = r.read(6)? as usize + 1;
    if mapping_count > MAX_MAPPINGS {
        return Err(err(
            E_VORBIS_CAP_MAPPINGS,
            format!("mapping count {} exceeds cap {}", mapping_count, MAX_MAPPINGS),
        ));
    }
    header.mapping_count = mapping_count;
    for i in 0..mapping_count {
        let kind = r.read(16)? as u16;
        if kind != 0 {
            return Err(err(E_VORBIS_MAPPING_TYPE, format!("Vorbis mapping type {} unsupported (only 0)", kind)));
        }
        let submaps = if r.read1()? { r.read(4)? + 1 } else { 1 };
        let mut coupling_steps = 0u32;
        if r.read1()? {
            coupling_steps = r.read(8)? + 1;
            let cbits = ilog(channels as u32 - 1);
            for _ in 0..coupling_steps {
                let magnitude = r.read(cbits)?;
                let angle = r.read(cbits)?;
                if magnitude == angle || magnitude >= channels as u32 || angle >= channels as u32 {
                    return Err(err(E_VORBIS_BAD_SETUP, "mapping coupling names invalid channels"));
                }
            }
        }
        if r.read(2)? != 0 {
            return Err(err(E_VORBIS_BAD_SETUP, "mapping reserved bits are nonzero"));
        }
        let mut mux = [0u8; 2];
        if submaps > 1 {
            for ch in 0..channels as usize {
                let m = r.read(4)? as u8;
                if m as u32 >= submaps {
                    return Err(err(E_VORBIS_BAD_SETUP, "mapping mux names missing submap"));
                }
                mux[ch] = m;
            }
        }
        let mut submap_floor = [0u8; 16];
        let mut submap_residue = [0u8; 16];
        for s in 0..submaps as usize {
            let _time_placeholder = r.read(8)?;
            let floor = r.read(8)? as u8;
            let residue = r.read(8)? as u8;
            if floor as usize >= floor_count || residue as usize >= residue_count {
                return Err(err(E_VORBIS_BAD_SETUP, "mapping submap floor/residue index out of range"));
            }
            submap_floor[s] = floor;
            submap_residue[s] = residue;
        }
        header.mappings[i] = Mapping {
            kind,
            submaps,
            coupling_steps,
            mux,
            submap_floor,
            submap_residue,
        };
    }

    // Modes.
    let mode_count = r.read(6)? as usize + 1;
    if mode_count > MAX_MODES {
        return Err(err(
            E_VORBIS_CAP_MODES,
            format!("mode count {} exceeds cap {}", mode_count, MAX_MODES),
        ));
    }
    header.mode_count = mode_count;
    for i in 0..mode_count {
        let blockflag = r.read1()?;
        let windowtype = r.read(16)?;
        let transformtype = r.read(16)?;
        let mapping = r.read(8)? as u8;
        if windowtype != 0 || transformtype != 0 {
            return Err(err(E_VORBIS_BAD_SETUP, "mode window or transform type is nonzero"));
        }
        if mapping as usize >= mapping_count {
            return Err(err(E_VORBIS_BAD_SETUP, "mode mapping index out of range"));
        }
        header.modes[i] = Mode { blockflag, mapping };
    }
    if !r.read1()? {
        return Err(err(E_VORBIS_BAD_FRAMING, "setup header framing bit is not set"));
    }
    Ok(header)
}

/// Parse one Ogg Vorbis file: all pages validated, three headers decoded.
pub fn parse_ogg_vorbis(bytes: &[u8]) -> Result<ParsedOgg, VorbisError> {
    let scan = scan_ogg(bytes, 3)?;
    if scan.headers.len() < 3 {
        return Err(err(
            E_VORBIS_BAD_HEADER,
            format!("stream has {} header packets; need identification, comment and setup", scan.headers.len()),
        ));
    }
    let (channels, sample_rate, blocksize_0, blocksize_1) = parse_identification(&scan.headers[0])?;
    let (vendor_len, comment_count) = parse_comment(&scan.headers[1])?;
    let mut header = parse_setup(&scan.headers[2], channels)?;
    header.channels = channels;
    header.sample_rate = sample_rate;
    header.blocksize_0 = blocksize_0;
    header.blocksize_1 = blocksize_1;
    header.vendor_len = vendor_len;
    header.comment_count = comment_count;
    Ok(ParsedOgg {
        serial: scan.serial,
        page_count: scan.page_count,
        packet_count: scan.packet_count,
        header,
    })
}

/// Slice 14c-2: hidden baked array layout for `ogg_file` directives.
/// cell 0 = byte length; cells 1.. = packed little-endian 4-byte words.
pub const MAX_OGG_FILES: usize = 4;

pub fn ogg_baked_cells(files: &[Vec<u8>]) -> Vec<(String, Vec<i32>)> {
    let mut out = Vec::new();
    for (i, bytes) in files.iter().enumerate() {
        let nwords = (bytes.len() + 3) / 4;
        let mut cells = Vec::with_capacity(1 + nwords);
        cells.push(bytes.len() as i32);
        for w in 0..nwords {
            let mut word = 0u32;
            for j in 0..4 {
                let k = w * 4 + j;
                if k < bytes.len() {
                    word |= (bytes[k] as u32) << (8 * j);
                }
            }
            cells.push(word as i32);
        }
        out.push((format!("__ogg_data{}", i), cells));
    }
    out
}

pub fn ogg_lower_snippet(files: &[Vec<u8>]) -> String {
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from baked .ogg files — do not edit.\n");
    out.push_str("global {\n");
    for (i, bytes) in files.iter().enumerate() {
        let cells = (1 + (bytes.len() + 3) / 4).max(4);
        out.push_str(&format!("  arr u32[{}] __ogg_data{}\n", cells, i));
    }
    out.push_str("}\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> Vec<u8> {
        let path = format!("{}/../tests/audio/{}", env!("CARGO_MANIFEST_DIR"), name);
        std::fs::read(&path).unwrap_or_else(|e| panic!("cannot read {}: {}", path, e))
    }

    #[test]
    fn birdsong_header_facts() {
        let bytes = fixture("birdsong.ogg");
        let parsed = parse_ogg_vorbis(&bytes).expect("birdsong.ogg must parse");
        let h = &parsed.header;
        assert_eq!(h.channels, 1);
        assert_eq!(h.sample_rate, 48_000);
        assert_eq!(h.blocksize_0, 256);
        assert_eq!(h.blocksize_1, 2048);
        assert_eq!(h.codebook_count, 39);
        assert_eq!(h.floor_count, 2);
        assert_eq!(h.floors[0].kind, 1);
        assert_eq!(h.floors[1].kind, 1);
        assert_eq!(h.residue_count, 2);
        assert_eq!(h.residues[0].kind, 1);
        assert_eq!(h.residues[1].kind, 1);
        assert_eq!(h.mapping_count, 2);
        assert_eq!(h.mode_count, 2);
        assert!(h.modes[0].blockflag == false);
        assert!(h.modes[1].blockflag == true);
        assert_eq!(parsed.page_count, 5);
        let info = parsed.info_lines();
        for line in ["channels=1", "sample_rate=48000", "codebooks=39", "floor_types=1,1", "residue_types=1,1", "mode_count=2"] {
            assert!(info.lines().any(|l| l == line), "missing info line {} in:\n{}", line, info);
        }
    }

    #[test]
    fn named_error_fixtures() {
        for (name, code) in [
            ("errors/ogg_bad_capture.ogg", E_OGG_BAD_CAPTURE),
            ("errors/ogg_bad_version.ogg", E_OGG_BAD_VERSION),
            ("errors/ogg_bad_serial.ogg", E_OGG_BAD_SERIAL),
            ("errors/ogg_truncated_page.ogg", E_OGG_TRUNCATED),
            ("errors/ogg_bad_crc.ogg", E_OGG_BAD_CRC),
            ("errors/ogg_cap_codebooks.ogg", E_VORBIS_CAP_CODEBOOKS),
            ("errors/ogg_cap_floors.ogg", E_VORBIS_CAP_FLOORS),
            ("errors/ogg_cap_residues.ogg", E_VORBIS_CAP_RESIDUES),
            ("errors/ogg_cap_mappings.ogg", E_VORBIS_CAP_MAPPINGS),
        ] {
            let bytes = fixture(name);
            let e = parse_ogg_vorbis(&bytes).expect_err(name);
            assert_eq!(e.code, code, "{} gave {}", name, e.render());
        }
    }

    #[test]
    fn crc_polynomial_matches_known_check() {
        // CRC of "123456789" with the non-reflected MSB-first 0x04c11db7 /
        // init 0 / no final xor variant is 0x89a1897f (Ogg's CRC).
        assert_eq!(ogg_crc32(b"123456789"), 0x89a1_897f);
    }
}
