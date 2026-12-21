//! Slice 14d-1: Ogg Opus container/header parser wrapper for the bake side
//! (`lilac forge opus --info <file>` and `opus_file` directives).
//!
//! The parser itself is runtime/src/opus.zig (which reuses the existing
//! runtime/src/ogg.zig page reader and CRC check), linked statically into
//! `lilac` by compiler/build.rs through opus_c.zig. This file only carries
//! the C ABI call, the plain info lines, and the `__opus_dataN` bake layout.

use std::ffi::CStr;
use std::fmt::Write as _;
use std::os::raw::c_char;

pub const E_OPUS_BAD_FILE: &str = "E_OPUS_BAD_FILE";
pub const E_OPUS_BAD_MAGIC: &str = "E_OPUS_BAD_MAGIC";
pub const E_OPUS_BAD_VERSION: &str = "E_OPUS_BAD_VERSION";
pub const E_OPUS_BAD_CHANNELS: &str = "E_OPUS_BAD_CHANNELS";
pub const E_OPUS_BAD_MAPPING: &str = "E_OPUS_BAD_MAPPING";
pub const E_OPUS_BAD_TAGS: &str = "E_OPUS_BAD_TAGS";
pub const E_OPUS_TRUNCATED: &str = "E_OPUS_TRUNCATED";
pub const E_OPUS_BAD_PACKET: &str = "E_OPUS_BAD_PACKET";
pub const E_OPUS_BAD_GRANULE: &str = "E_OPUS_BAD_GRANULE";

#[repr(C)]
#[derive(Debug, Default, Clone, Copy)]
struct COpusInfo {
    version: u64,
    channels: u64,
    pre_skip: u64,
    input_sample_rate: u64,
    output_gain: i64,
    mapping_family: u64,
    stream_count: u64,
    coupled_count: u64,
    vendor_len: u64,
    comment_count: u64,
    pages: u64,
    packets: u64,
    total_frames: u64,
    toc_config: u64,
    first_granule: u64,
    last_granule: u64,
}

extern "C" {
    fn lila_opus_parse(data: *const u8, len: usize, out: *mut COpusInfo) -> i32;
    fn lila_opus_last_error() -> *const c_char;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpusError {
    pub code: String,
    pub msg: String,
}

impl OpusError {
    pub fn render(&self) -> String {
        format!("error[{}]: {}", self.code, self.msg)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OpusInfo {
    pub version: u32,
    pub channels: u32,
    pub pre_skip: u32,
    pub input_sample_rate: u32,
    pub output_gain: i32,
    pub mapping_family: u32,
    pub stream_count: u32,
    pub coupled_count: u32,
    pub vendor_len: u32,
    pub comment_count: u32,
    pub pages: u32,
    pub packets: u32,
    pub total_frames: u64,
    pub toc_config: u32,
    pub first_granule: u64,
    pub last_granule: u64,
}

impl OpusInfo {
    /// Plain lines checked by `scripts/test_opus_parse.sh`. `toc_config` is
    /// the config number of the first audio packet; `first_granule` and
    /// `last_granule` are the first and last audio-page granule positions.
    pub fn info_lines(&self) -> String {
        let mut s = String::new();
        let _ = writeln!(s, "channels={}", self.channels);
        let _ = writeln!(s, "input_sample_rate={}", self.input_sample_rate);
        let _ = writeln!(s, "pre_skip={}", self.pre_skip);
        let _ = writeln!(s, "packets={}", self.packets);
        let _ = writeln!(s, "total_frames_48k={}", self.total_frames);
        let _ = writeln!(s, "toc_config={}", self.toc_config);
        let _ = writeln!(s, "mapping_family={}", self.mapping_family);
        let _ = writeln!(s, "first_granule={}", self.first_granule);
        let _ = writeln!(s, "last_granule={}", self.last_granule);
        s
    }
}

pub fn parse_opus(bytes: &[u8]) -> Result<OpusInfo, OpusError> {
    let mut raw = COpusInfo::default();
    let rc = unsafe { lila_opus_parse(bytes.as_ptr(), bytes.len(), &mut raw) };
    if rc != 0 {
        let code = unsafe { CStr::from_ptr(lila_opus_last_error()) }
            .to_string_lossy()
            .into_owned();
        return Err(OpusError { code, msg: "invalid Ogg Opus stream".to_string() });
    }
    Ok(OpusInfo {
        version: raw.version as u32,
        channels: raw.channels as u32,
        pre_skip: raw.pre_skip as u32,
        input_sample_rate: raw.input_sample_rate as u32,
        output_gain: raw.output_gain as i32,
        mapping_family: raw.mapping_family as u32,
        stream_count: raw.stream_count as u32,
        coupled_count: raw.coupled_count as u32,
        vendor_len: raw.vendor_len as u32,
        comment_count: raw.comment_count as u32,
        pages: raw.pages as u32,
        packets: raw.packets as u32,
        total_frames: raw.total_frames,
        toc_config: raw.toc_config as u32,
        first_granule: raw.first_granule,
        last_granule: raw.last_granule,
    })
}

/// Slice 14d-1: hidden baked array layout for `opus_file` directives.
/// cell 0 = byte length; cells 1.. = packed little-endian 4-byte words.
pub const MAX_OPUS_FILES: usize = 4;

pub fn opus_baked_cells(files: &[Vec<u8>]) -> Vec<(String, Vec<i32>)> {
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
        out.push((format!("__opus_data{}", i), cells));
    }
    out
}

pub fn opus_lower_snippet(files: &[Vec<u8>]) -> String {
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from baked .opus files — do not edit.\n");
    out.push_str("global {\n");
    for (i, bytes) in files.iter().enumerate() {
        let cells = (1 + (bytes.len() + 3) / 4).max(4);
        out.push_str(&format!("  arr u32[{}] __opus_data{}\n", cells, i));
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
    fn opus_music_header_and_toc_facts() {
        let bytes = fixture("opus_music.opus");
        let info = parse_opus(&bytes).expect("opus_music.opus must parse");
        assert_eq!(info.version, 1);
        assert_eq!(info.channels, 2);
        assert_eq!(info.pre_skip, 312);
        assert_eq!(info.input_sample_rate, 48_000);
        assert_eq!(info.output_gain, 0);
        assert_eq!(info.mapping_family, 0);
        assert_eq!(info.pages, 4);
        assert_eq!(info.packets, 21);
        assert_eq!(info.total_frames, 19_680);
        assert_eq!(info.toc_config, 31);
        assert_eq!(info.first_granule, 12_480);
        assert_eq!(info.last_granule, 19_512);
        let info_text = info.info_lines();
        for line in [
            "channels=2",
            "input_sample_rate=48000",
            "pre_skip=312",
            "packets=21",
            "total_frames_48k=19680",
            "toc_config=31",
            "mapping_family=0",
            "first_granule=12480",
            "last_granule=19512",
        ] {
            assert!(info_text.lines().any(|l| l == line), "missing '{}' in:\n{}", line, info_text);
        }
    }

    #[test]
    fn opus_named_error_fixtures() {
        for (name, code) in [
            ("errors/opus_bad_magic.opus", E_OPUS_BAD_MAGIC),
            ("errors/opus_bad_version.opus", E_OPUS_BAD_VERSION),
            ("errors/opus_bad_channels.opus", E_OPUS_BAD_CHANNELS),
            ("errors/opus_bad_mapping.opus", E_OPUS_BAD_MAPPING),
            ("errors/opus_bad_tags.opus", E_OPUS_BAD_TAGS),
            ("errors/opus_truncated.opus", E_OPUS_TRUNCATED),
            ("errors/opus_bad_packet.opus", E_OPUS_BAD_PACKET),
            ("errors/opus_bad_granule.opus", E_OPUS_BAD_GRANULE),
            ("errors/opus_bad_crc.opus", "E_OGG_BAD_CRC"),
        ] {
            let bytes = fixture(name);
            let err = parse_opus(&bytes).expect_err(name);
            assert_eq!(err.code, code, "{} gave {}", name, err.code);
        }
    }

    #[test]
    fn opus_baked_cells_roundtrip() {
        let bytes = fixture("opus_music.opus");
        let baked = opus_baked_cells(&[bytes.clone()]);
        assert_eq!(baked.len(), 1);
        assert_eq!(baked[0].0, "__opus_data0");
        let cells = &baked[0].1;
        assert_eq!(cells[0] as usize, bytes.len());
        assert_eq!(cells.len(), 1 + (bytes.len() + 3) / 4);
        let mut rebuilt = Vec::with_capacity(bytes.len());
        for &word in &cells[1..] {
            for j in 0..4 {
                let k = rebuilt.len();
                if k < bytes.len() {
                    rebuilt.push(((word as u32 >> (8 * j)) & 0xFF) as u8);
                }
            }
        }
        assert_eq!(rebuilt, bytes);
        let snippet = opus_lower_snippet(&[bytes]);
        assert!(snippet.contains("__opus_data0"));
    }
}
