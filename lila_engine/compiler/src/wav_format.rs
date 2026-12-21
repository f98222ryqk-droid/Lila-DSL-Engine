//! Slice 14a: forge WAV bake (`lilac forge wav`) and `.lilawav` reader.
//!
//! Supported input: uncompressed PCM WAV, 16-bit signed or 8-bit unsigned,
//! mono or stereo, 48,000 Hz. Output `.lilawav` is all-integer little-endian:
//!   0  magic "LWA1"
//!   4  version u16 = 1
//!   6  channels u8 (1 or 2)
//!   7  source bits u8 (8 or 16)
//!   8  sample_rate u32 = 48000
//!  12  frame_count u32
//!  16  frame_count * channels i16 Q1.15 samples (interleaved)
//!
//! 8-bit unsigned PCM is converted at bake time to Q1.15 as
//! `(u8 - 128) << 8`; 16-bit PCM is already Q1.15 and is stored unchanged.

pub const E_WAV_BAD_FILE: &str = "E_WAV_BAD_FILE";
pub const E_WAV_BAD_RIFF: &str = "E_WAV_BAD_RIFF";
pub const E_WAV_BAD_FORMAT: &str = "E_WAV_BAD_FORMAT";
pub const E_WAV_COMPRESSED: &str = "E_WAV_COMPRESSED";
pub const E_WAV_BAD_BITS: &str = "E_WAV_BAD_BITS";
pub const E_WAV_BAD_CHANNELS: &str = "E_WAV_BAD_CHANNELS";
pub const E_WAV_BAD_RATE: &str = "E_WAV_BAD_RATE";
pub const E_WAV_BAD_DATA: &str = "E_WAV_BAD_DATA";

pub const SAMPLE_RATE: u32 = 48_000;
pub const MAX_CLIPS: usize = 8;
pub const MAX_CLIP_SAMPLES: usize = 131_072;

#[derive(Debug, Clone)]
pub struct WavError {
    pub code: &'static str,
    pub msg: String,
}

impl WavError {
    pub fn render(&self) -> String {
        format!("error[{}]: {}", self.code, self.msg)
    }
}

fn err(code: &'static str, msg: impl Into<String>) -> WavError {
    WavError { code, msg: msg.into() }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WavClip {
    pub sample_rate: u32,
    pub channels: u16,
    pub bits: u16,
    pub samples: Vec<i16>,
}

impl WavClip {
    pub fn frames(&self) -> usize {
        if self.channels == 0 { 0 } else { self.samples.len() / self.channels as usize }
    }
}

fn le16(b: &[u8], o: usize) -> u16 {
    u16::from_le_bytes([b[o], b[o + 1]])
}
fn le32(b: &[u8], o: usize) -> u32 {
    u32::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]])
}

pub fn parse_wav(bytes: &[u8]) -> Result<WavClip, WavError> {
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err(err(E_WAV_BAD_RIFF, "not a RIFF/WAVE file"));
    }
    let mut fmt: Option<(u16, u16, u32, u16)> = None;
    let mut data: Option<&[u8]> = None;
    let mut p = 12usize;
    while p + 8 <= bytes.len() {
        let id = &bytes[p..p + 4];
        let sz = le32(bytes, p + 4) as usize;
        let start = p + 8;
        if start + sz > bytes.len() {
            return Err(err(E_WAV_BAD_DATA, "RIFF chunk runs past end of file"));
        }
        let chunk = &bytes[start..start + sz];
        if id == b"fmt " {
            if sz < 16 {
                return Err(err(E_WAV_BAD_FORMAT, "fmt chunk is shorter than 16 bytes"));
            }
            let tag = le16(chunk, 0);
            let ch = le16(chunk, 2);
            let rate = le32(chunk, 4);
            let bits = le16(chunk, 14);
            if tag != 1 {
                return Err(err(E_WAV_COMPRESSED, format!("WAV format tag {} is compressed/unsupported (only PCM tag 1 is supported)", tag)));
            }
            if ch != 1 && ch != 2 {
                return Err(err(E_WAV_BAD_CHANNELS, format!("WAV channels {} unsupported (only mono/stereo)", ch)));
            }
            if rate != SAMPLE_RATE {
                return Err(err(E_WAV_BAD_RATE, format!("WAV sample rate {} unsupported (must be {})", rate, SAMPLE_RATE)));
            }
            if bits != 8 && bits != 16 {
                return Err(err(E_WAV_BAD_BITS, format!("WAV bits per sample {} unsupported (only 8 or 16)", bits)));
            }
            fmt = Some((ch, bits, rate, tag));
        } else if id == b"data" {
            data = Some(chunk);
        }
        p = start + sz + (sz & 1);
    }
    let (ch, bits, rate, _tag) = fmt.ok_or_else(|| err(E_WAV_BAD_FORMAT, "missing fmt chunk"))?;
    let raw = data.ok_or_else(|| err(E_WAV_BAD_DATA, "missing data chunk"))?;
    let bps = (bits / 8) as usize;
    let block = bps * ch as usize;
    if raw.is_empty() || raw.len() % block != 0 {
        return Err(err(E_WAV_BAD_DATA, format!("data chunk {} bytes is not a non-empty whole number of frames (block {})", raw.len(), block)));
    }
    let frames = raw.len() / block;
    let nsamp = frames * ch as usize;
    if nsamp > MAX_CLIP_SAMPLES {
        return Err(err(E_WAV_BAD_DATA, format!("clip has {} samples, cap is {}", nsamp, MAX_CLIP_SAMPLES)));
    }
    let mut samples = Vec::with_capacity(nsamp);
    if bits == 16 {
        for i in 0..nsamp {
            samples.push(i16::from_le_bytes([raw[i * 2], raw[i * 2 + 1]]));
        }
    } else {
        for &b in raw {
            samples.push((((b as i32) - 128) << 8) as i16);
        }
    }
    Ok(WavClip { sample_rate: rate, channels: ch, bits, samples })
}

pub fn write_lilawav(c: &WavClip) -> Vec<u8> {
    let frames = c.frames() as u32;
    let mut out = Vec::with_capacity(16 + c.samples.len() * 2);
    out.extend_from_slice(b"LWA1");
    out.extend_from_slice(&1u16.to_le_bytes());
    out.push(c.channels as u8);
    out.push(c.bits as u8);
    out.extend_from_slice(&c.sample_rate.to_le_bytes());
    out.extend_from_slice(&frames.to_le_bytes());
    for s in &c.samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    out
}

pub fn read_lilawav(bytes: &[u8]) -> Result<WavClip, WavError> {
    if bytes.len() < 16 || &bytes[0..4] != b"LWA1" {
        return Err(err(E_WAV_BAD_RIFF, "not a LWA1 .lilawav file"));
    }
    let ver = le16(bytes, 4);
    if ver != 1 {
        return Err(err(E_WAV_BAD_FORMAT, format!(".lilawav version {} unsupported", ver)));
    }
    let ch = bytes[6];
    let bits = bytes[7];
    let rate = le32(bytes, 8);
    let frames = le32(bytes, 12) as usize;
    if ch != 1 && ch != 2 {
        return Err(err(E_WAV_BAD_CHANNELS, format!(".lilawav channels {} unsupported", ch)));
    }
    if bits != 8 && bits != 16 {
        return Err(err(E_WAV_BAD_BITS, format!(".lilawav bits {} unsupported", bits)));
    }
    if rate != SAMPLE_RATE {
        return Err(err(E_WAV_BAD_RATE, format!(".lilawav rate {} unsupported", rate)));
    }
    if frames == 0 {
        return Err(err(E_WAV_BAD_DATA, ".lilawav has zero frames"));
    }
    let nsamp = frames * ch as usize;
    if nsamp > MAX_CLIP_SAMPLES {
        return Err(err(E_WAV_BAD_DATA, format!(".lilawav has {} samples, cap is {}", nsamp, MAX_CLIP_SAMPLES)));
    }
    let need = 16 + nsamp * 2;
    if bytes.len() != need {
        return Err(err(E_WAV_BAD_DATA, format!(".lilawav is {} bytes, need {} for {} frames", bytes.len(), need, frames)));
    }
    let mut samples = Vec::with_capacity(nsamp);
    for i in 0..nsamp {
        let o = 16 + i * 2;
        samples.push(i16::from_le_bytes([bytes[o], bytes[o + 1]]));
    }
    Ok(WavClip { sample_rate: rate, channels: ch as u16, bits: bits as u16, samples })
}

/// Baked cold-data cells for each clip: [rate, channels, bits, frames, samples...]
/// where each sample is stored as its low 16 bits (0..65535). The checker
/// attaches these to the v6 baked trailer so the loader fills the GARR plane
/// before init runs (zero instructions, zero init-time copy).
pub fn baked_cells(clips: &[WavClip]) -> Vec<(String, Vec<i32>)> {
    let mut out = Vec::new();
    for (i, c) in clips.iter().enumerate() {
        let mut cells = Vec::with_capacity(4 + c.samples.len());
        cells.push(c.sample_rate as i32);
        cells.push(c.channels as i32);
        cells.push(c.bits as i32);
        cells.push(c.frames() as i32);
        for &sv in &c.samples {
            cells.push((sv as u16) as i32);
        }
        out.push((format!("__wav_data{}", i), cells));
    }
    out
}

/// Lower baked clips into hidden global arrays + one small `__wav_init`
/// that calls `audio_clip_load(index, __wav_dataN)` at engine init.
pub fn lower_snippet(clips: &[WavClip]) -> String {
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from baked .lilawav clips — do not edit.\n");
    out.push_str("global {\n");
    for (i, c) in clips.iter().enumerate() {
        let nsamp = c.samples.len();
        out.push_str(&format!("  arr u32[{}] __wav_data{}\n", (4 + nsamp).max(4), i));
    }
    out.push_str("}\n");
    out.push_str("fn __wav_init() {\n");
    for (i, _c) in clips.iter().enumerate() {
        out.push_str(&format!("  let wav_ok{} = audio_clip_load({}, __wav_data{});\n", i, i, i));
        out.push_str(&format!("  let wav_keep{} = wav_ok{};\n", i, i));
    }
    out.push_str("}\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> &'static [u8] {
        match name {
            "bad_riff" => include_bytes!("../../tests/audio/errors/bad_riff.wav"),
            "bad_format" => include_bytes!("../../tests/audio/errors/bad_format.wav"),
            "compressed" => include_bytes!("../../tests/audio/errors/compressed.wav"),
            "bad_bits" => include_bytes!("../../tests/audio/errors/bad_bits.wav"),
            "bad_channels" => include_bytes!("../../tests/audio/errors/bad_channels.wav"),
            "bad_rate" => include_bytes!("../../tests/audio/errors/bad_rate.wav"),
            "bad_data" => include_bytes!("../../tests/audio/errors/bad_data.wav"),
            "music" => include_bytes!("../../tests/audio/music.wav"),
            "sfx" => include_bytes!("../../tests/audio/sfx.wav"),
            _ => panic!("unknown fixture"),
        }
    }

    #[test]
    fn wav_bake_16bit_stereo_music() {
        let c = parse_wav(fixture("music")).unwrap();
        assert_eq!((c.sample_rate, c.channels, c.bits), (48000, 2, 16));
        assert_eq!(c.frames(), 4800);
        assert_eq!(c.samples.len(), 9600);
        let round = read_lilawav(&write_lilawav(&c)).unwrap();
        assert_eq!(round, c);
    }

    #[test]
    fn wav_bake_8bit_mono_sfx() {
        let c = parse_wav(fixture("sfx")).unwrap();
        assert_eq!((c.sample_rate, c.channels, c.bits), (48000, 1, 8));
        assert_eq!(c.frames(), 2400);
        let peak = c.samples.iter().map(|&s| (s as i32).abs()).max().unwrap();
        assert_eq!(peak, 10240);
        assert_eq!(read_lilawav(&write_lilawav(&c)).unwrap(), c);
    }

    #[test]
    fn wav_error_bad_riff() {
        assert_eq!(parse_wav(fixture("bad_riff")).unwrap_err().code, E_WAV_BAD_RIFF);
    }
    #[test]
    fn wav_error_bad_format() {
        assert_eq!(parse_wav(fixture("bad_format")).unwrap_err().code, E_WAV_BAD_FORMAT);
    }
    #[test]
    fn wav_error_compressed() {
        assert_eq!(parse_wav(fixture("compressed")).unwrap_err().code, E_WAV_COMPRESSED);
    }
    #[test]
    fn wav_error_bad_bits() {
        assert_eq!(parse_wav(fixture("bad_bits")).unwrap_err().code, E_WAV_BAD_BITS);
    }
    #[test]
    fn wav_error_bad_channels() {
        assert_eq!(parse_wav(fixture("bad_channels")).unwrap_err().code, E_WAV_BAD_CHANNELS);
    }
    #[test]
    fn wav_error_bad_rate() {
        assert_eq!(parse_wav(fixture("bad_rate")).unwrap_err().code, E_WAV_BAD_RATE);
    }
    #[test]
    fn wav_error_bad_data() {
        assert_eq!(parse_wav(fixture("bad_data")).unwrap_err().code, E_WAV_BAD_DATA);
    }
    #[test]
    fn wav_error_bad_file_read_write() {
        let path = "/nonexistent/freebuff-no-such.wav";
        assert!(std::fs::read(path).is_err());
        let e = err(E_WAV_BAD_FILE, format!("cannot read '{}'", path));
        assert!(e.render().starts_with("error[E_WAV_BAD_FILE]"));
    }
    #[test]
    fn wav_lower_is_baked_small_init() {
        let c = parse_wav(fixture("music")).unwrap();
        let cells = baked_cells(std::slice::from_ref(&c));
        assert_eq!(cells.len(), 1);
        assert_eq!(cells[0].0, "__wav_data0");
        assert_eq!(cells[0].1.len(), 4 + 9600);
        assert_eq!(cells[0].1[0], 48000);
        let snip = lower_snippet(std::slice::from_ref(&c));
        assert!(snip.contains("fn __wav_init()"));
        assert!(snip.contains("audio_clip_load(0, __wav_data0)"));
        assert_eq!(snip.matches("audio_clip_load(").count(), 1);
        assert!(snip.lines().count() < 20);
    }
    #[test]
    fn lilawav_rejects_bad_header() {
        assert_eq!(read_lilawav(b"NOPE").unwrap_err().code, E_WAV_BAD_RIFF);
        let mut b = write_lilawav(&parse_wav(fixture("sfx")).unwrap());
        b[8] = 0;
        b[9] = 0;
        b[10] = 0;
        b[11] = 0;
        assert_eq!(read_lilawav(&b).unwrap_err().code, E_WAV_BAD_RATE);
    }
}
