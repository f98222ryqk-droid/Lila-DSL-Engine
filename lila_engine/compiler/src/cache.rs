//! O3: `.lilacache/` content-addressed build cache.
//!
//! Four expensive dev-time steps can be reused when their *content* inputs and
//! options did not change:
//!   - `wavfit`   : `opt::audio` wav -> synthesis fit (CLI `lilac wavfit` and
//!                  build-time `sfx #x { from: "y.wav" }`)
//!   - `gltf`     : `lilac gltf` glTF/GLB -> `.lilamesh`
//!   - `nav`      : `lilac nav` `.lilascene` -> `.linav` bake
//!   - `wgsl`     : `lilac wgsl` naga validation
//!
//! Key = SHA-256 over a length-prefixed canonical field list:
//!   schema (`o3-key-v1`) + tool version + step name + step algorithm version
//!   + every option that changes the output + the actual input bytes
//!   (including referenced external glTF buffers/images).
//! File path and mtime are never key fields, so a copy with new mtime hits.
//!
//! Entry file: `.lilacache/<step>/<key>.entry`. It stores an 8-byte magic,
//! cache format version, tool version, key, payload length, payload and a
//! SHA-256 over all preceding bytes. Any malformed, truncated, checksum-bad,
//! wrong-key or wrong-version entry is a miss (never an error). Writes use a
//! temp file + rename so readers never see a partial entry.
//!
//! Default root: `<project root>/.lilacache`, where project root is the
//! nearest ancestor of the current directory holding `.git` or `lila_engine/`
//! (falling back to cwd). `LILA_CACHE_DIR` overrides the root. The cache is
//! disabled with `--no-cache` or `LILA_NO_CACHE=1`; `--clean-cache` (or
//! deleting the directory) clears it. `LILA_CACHE_TRACE=1` prints hit/miss
//! lines to stderr for diagnostics and tests. `LILA_CACHE_TOOL_VERSION`
//! overrides the key's tool version (used to test version invalidation).

use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};

pub const CACHE_MAGIC: &[u8; 8] = b"LILCACHE";
pub const CACHE_FORMAT_VERSION: u32 = 1;
pub const KEY_SCHEMA: &str = "o3-key-v1";
pub const WAVFIT_ALGO: &str = "audio-fit-v1";
pub const GLTF_ALGO: &str = "gltf-lilamesh-v1";
pub const NAV_ALGO: &str = "nav-bake-v1";
pub const WGSL_ALGO: &str = "wgsl-naga-0.14-allcaps-v1";

#[derive(Clone, Debug)]
pub struct Config {
    pub enabled: bool,
    pub root: PathBuf,
    pub tool_version: String,
    pub trace: bool,
}

static CONFIG: OnceLock<Config> = OnceLock::new();
static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

fn env_on(name: &str) -> bool {
    matches!(std::env::var(name).ok().as_deref(), Some("1") | Some("true") | Some("TRUE") | Some("yes") | Some("on"))
}

pub fn default_tool_version() -> String {
    if let Ok(v) = std::env::var("LILA_CACHE_TOOL_VERSION") {
        if !v.is_empty() {
            return v;
        }
    }
    format!("lilac-{}+naga-0.14", env!("CARGO_PKG_VERSION"))
}

fn default_root() -> PathBuf {
    if let Ok(d) = std::env::var("LILA_CACHE_DIR") {
        if !d.is_empty() {
            return PathBuf::from(d);
        }
    }
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let mut cur: &Path = &cwd;
    loop {
        if cur.join(".git").exists() || cur.join("lila_engine").is_dir() {
            return cur.join(".lilacache");
        }
        match cur.parent() {
            Some(p) if p != cur => cur = p,
            _ => break,
        }
    }
    cwd.join(".lilacache")
}

/// Initialize the process cache config from CLI global flags and env.
/// Call once at CLI startup; library callers that never call it stay uncached.
pub fn init(no_cache: bool, clean: bool, dir: Option<String>) -> &'static Config {
    let root = match dir {
        Some(d) if !d.is_empty() => PathBuf::from(d),
        _ => default_root(),
    };
    let enabled = !(no_cache || env_on("LILA_NO_CACHE"));
    let cfg = Config {
        enabled,
        root: root.clone(),
        tool_version: default_tool_version(),
        trace: env_on("LILA_CACHE_TRACE"),
    };
    if clean {
        let _ = std::fs::remove_dir_all(&root);
    }
    CONFIG.get_or_init(|| cfg)
}

pub fn config() -> Config {
    CONFIG
        .get()
        .cloned()
        .unwrap_or_else(|| Config {
            enabled: false,
            root: PathBuf::new(),
            tool_version: default_tool_version(),
            trace: env_on("LILA_CACHE_TRACE"),
        })
}

pub fn is_enabled() -> bool {
    if CONFIG.get().is_some() {
        CONFIG.get().map(|c| c.enabled).unwrap_or(false)
    } else {
        // Library callers (cargo tests, embedded wasm) stay uncached unless
        // env explicitly enables it; CLI init sets the real config.
        !env_on("LILA_NO_CACHE") && env_on("LILA_CACHE_LIBRARY")
    }
}

fn trace(cfg: &Config, msg: &str) {
    if cfg.trace {
        eprintln!("[cache] {}", msg);
    }
}

fn put_u32(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn put_field(out: &mut Vec<u8>, name: &str, value: &[u8]) {
    put_u32(out, name.len() as u32);
    out.extend_from_slice(name.as_bytes());
    out.extend_from_slice(&(value.len() as u64).to_le_bytes());
    out.extend_from_slice(value);
}

/// Canonical length-prefixed key builder. The field names and order are part
/// of the key contract.
pub struct KeyBuilder {
    buf: Vec<u8>,
}

impl KeyBuilder {
    pub fn new(step: &str, algo: &str) -> Self {
        let cfg = config();
        let mut b = KeyBuilder { buf: Vec::new() };
        put_field(&mut b.buf, "schema", KEY_SCHEMA.as_bytes());
        put_field(&mut b.buf, "tool_version", cfg.tool_version.as_bytes());
        put_field(&mut b.buf, "step", step.as_bytes());
        put_field(&mut b.buf, "algo", algo.as_bytes());
        b
    }
    pub fn field(mut self, name: &str, value: &[u8]) -> Self {
        put_field(&mut self.buf, name, value);
        self
    }
    pub fn field_str(self, name: &str, value: &str) -> Self {
        self.field(name, value.as_bytes())
    }
    pub fn field_bool(self, name: &str, value: bool) -> Self {
        self.field(name, &[value as u8])
    }
    pub fn field_i64(self, name: &str, value: i64) -> Self {
        self.field(name, &value.to_le_bytes())
    }
    pub fn fields(mut self, name: &str, values: &[Vec<u8>]) -> Self {
        put_field(&mut self.buf, &format!("{}:count", name), &(values.len() as u64).to_le_bytes());
        for (i, v) in values.iter().enumerate() {
            put_field(&mut self.buf, &format!("{}:{}", name, i), v);
        }
        self
    }
    pub fn finish(self) -> String {
        crate::forge::sha256(&self.buf)
    }
}

pub fn wavfit_key(wav: &[u8]) -> String {
    KeyBuilder::new("wavfit", WAVFIT_ALGO).field("input:wav", wav).finish()
}

pub fn gltf_key(file_bytes: &[u8], suffix_is_glb: bool, external_buffers: &[Vec<u8>], external_images: &[Vec<u8>]) -> String {
    KeyBuilder::new("gltf", GLTF_ALGO)
        .field_bool("option:suffix_is_glb", suffix_is_glb)
        .field("input:container", file_bytes)
        .fields("input:external_buffer", external_buffers)
        .fields("input:external_image", external_images)
        .finish()
}

pub fn nav_key(scene: &[u8], cell: i64, radius: i64, height: i64, slope: i64) -> String {
    KeyBuilder::new("nav", NAV_ALGO)
        .field_i64("option:cell_raw", cell)
        .field_i64("option:radius_raw", radius)
        .field_i64("option:height_raw", height)
        .field_i64("option:slope_raw", slope)
        .field("input:scene", scene)
        .finish()
}

pub fn wgsl_key(src: &str, name: &str) -> String {
    KeyBuilder::new("wgsl", WGSL_ALGO)
        .field_str("option:name", name)
        .field("input:wgsl", src.as_bytes())
        .finish()
}

pub fn encode_entry(tool_version: &str, key: &str, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(payload.len() + 128);
    out.extend_from_slice(CACHE_MAGIC);
    put_u32(&mut out, CACHE_FORMAT_VERSION);
    put_u32(&mut out, tool_version.len() as u32);
    out.extend_from_slice(tool_version.as_bytes());
    put_u32(&mut out, key.len() as u32);
    out.extend_from_slice(key.as_bytes());
    out.extend_from_slice(&(payload.len() as u64).to_le_bytes());
    out.extend_from_slice(payload);
    let digest = crate::forge::pak::sha256_raw(&out);
    out.extend_from_slice(&digest);
    out
}

/// Returns the payload only when magic, format version, tool version, key,
/// payload length, exact file length and whole-entry SHA-256 all match.
/// Any failure is `None` (treated as a cache miss by callers).
pub fn decode_entry(bytes: &[u8], expected_key: &str, expected_tool: &str) -> Option<Vec<u8>> {
    if bytes.len() < CACHE_MAGIC.len() + 4 + 4 + 4 + 8 + 32 {
        return None;
    }
    if &bytes[..CACHE_MAGIC.len()] != CACHE_MAGIC {
        return None;
    }
    let mut p = CACHE_MAGIC.len();
    let rd_u32 = |p: &mut usize| -> Option<u32> {
        let s = bytes.get(*p..*p + 4)?;
        *p += 4;
        Some(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
    };
    let ver = rd_u32(&mut p)?;
    if ver != CACHE_FORMAT_VERSION {
        return None;
    }
    let tv_len = rd_u32(&mut p)? as usize;
    if tv_len > 256 {
        return None;
    }
    let tv = bytes.get(p..p + tv_len)?;
    p += tv_len;
    if tv != expected_tool.as_bytes() {
        return None;
    }
    let key_len = rd_u32(&mut p)? as usize;
    if key_len > 256 {
        return None;
    }
    let key = bytes.get(p..p + key_len)?;
    p += key_len;
    if key != expected_key.as_bytes() {
        return None;
    }
    let plen = {
        let s = bytes.get(p..p + 8)?;
        p += 8;
        u64::from_le_bytes([s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]]) as usize
    };
    let total = p.checked_add(plen)?.checked_add(32)?;
    if total != bytes.len() {
        return None;
    }
    let payload = &bytes[p..p + plen];
    let want = &bytes[p + plen..];
    let got = crate::forge::pak::sha256_raw(&bytes[..p + plen]);
    if got.as_slice() != want {
        return None;
    }
    Some(payload.to_vec())
}

pub fn entry_path(root: &Path, step: &str, key: &str) -> PathBuf {
    root.join(step).join(format!("{}.entry", key))
}

pub fn lookup_in(cfg: &Config, step: &str, key: &str) -> Option<Vec<u8>> {
    if !cfg.enabled {
        return None;
    }
    let path = entry_path(&cfg.root, step, key);
    let bytes = match std::fs::read(&path) {
        Ok(b) => b,
        Err(_) => {
            trace(cfg, &format!("miss {} key={}", step, key));
            return None;
        }
    };
    match decode_entry(&bytes, key, &cfg.tool_version) {
        Some(p) => {
            trace(cfg, &format!("hit {} key={}", step, key));
            Some(p)
        }
        None => {
            // Corrupt / truncated / wrong version / wrong key: miss, never an
            // error. Remove the bad entry so the next store rewrites it clean.
            let _ = std::fs::remove_file(&path);
            trace(cfg, &format!("miss-invalid {} key={}", step, key));
            None
        }
    }
}

pub fn store_in(cfg: &Config, step: &str, key: &str, payload: &[u8]) {
    if !cfg.enabled {
        return;
    }
    let dir = cfg.root.join(step);
    if std::fs::create_dir_all(&dir).is_err() {
        return;
    }
    let entry = encode_entry(&cfg.tool_version, key, payload);
    let n = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp = dir.join(format!(".tmp-{}-{}", std::process::id(), n));
    if std::fs::write(&tmp, &entry).is_err() {
        let _ = std::fs::remove_file(&tmp);
        return;
    }
    let dst = entry_path(&cfg.root, step, key);
    if std::fs::rename(&tmp, &dst).is_err() {
        let _ = std::fs::remove_file(&tmp);
        return;
    }
    trace(cfg, &format!("store {} key={}", step, key));
}

pub fn remove(step: &str, key: &str) {
    let cfg = config();
    let _ = std::fs::remove_file(entry_path(&cfg.root, step, key));
}

pub fn lookup(step: &str, key: &str) -> Option<Vec<u8>> {
    let cfg = config();
    lookup_in(&cfg, step, key)
}

pub fn store(step: &str, key: &str, payload: &[u8]) {
    let cfg = config();
    store_in(&cfg, step, key, payload);
}

/// Hit returns the stored bytes. Miss computes, stores, and returns them.
/// A failed compute is never stored and its error is passed through.
pub fn get_or_compute_validated<V, F>(step: &str, key: &str, validate: V, compute: F) -> Result<Vec<u8>, String>
where
    V: FnOnce(&[u8]) -> bool,
    F: FnOnce() -> Result<Vec<u8>, String>,
{
    let cfg = config();
    if let Some(p) = lookup_in(&cfg, step, key) {
        if validate(&p) {
            return Ok(p);
        }
        trace(&cfg, &format!("miss-invalid {} key={}", step, key));
        let _ = std::fs::remove_file(entry_path(&cfg.root, step, key));
    }
    let p = compute()?;
    store_in(&cfg, step, key, &p);
    Ok(p)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_cfg(root: PathBuf, tool: &str) -> Config {
        Config { enabled: true, root, tool_version: tool.to_string(), trace: false }
    }

    #[test]
    fn key_ignores_path_and_mtime_and_covers_options() {
        let a = wavfit_key(b"RIFFxxxxWAVE");
        let b = wavfit_key(b"RIFFxxxxWAVE");
        assert_eq!(a, b);
        assert_ne!(a, wavfit_key(b"RIFFyyyyWAVE"));
        assert_ne!(nav_key(b"s", 1, 2, 3, 4), nav_key(b"s", 2, 2, 3, 4));
        assert_ne!(wgsl_key("fn f() {}", "a"), wgsl_key("fn f() {}", "b"));
        assert_ne!(gltf_key(b"g", false, &[], &[]), gltf_key(b"g", true, &[], &[]));
        assert_ne!(gltf_key(b"g", false, &[b"x".to_vec()], &[]), gltf_key(b"g", false, &[], &[]));
    }

    #[test]
    fn entry_roundtrip_and_rejections() {
        let key = wavfit_key(b"abc");
        let payload = b"payload\x00bytes";
        let e = encode_entry("tool-1", &key, payload);
        assert_eq!(decode_entry(&e, &key, "tool-1"), Some(payload.to_vec()));
        assert_eq!(decode_entry(&e, &key, "tool-2"), None);
        assert_eq!(decode_entry(&e, "other-key", "tool-1"), None);
        let mut flip = e.clone();
        let mid = flip.len() / 2;
        flip[mid] ^= 1;
        assert_eq!(decode_entry(&flip, &key, "tool-1"), None);
        assert_eq!(decode_entry(&e[..e.len() - 1], &key, "tool-1"), None);
        let mut ver = e.clone();
        ver[8] = 9;
        assert_eq!(decode_entry(&ver, &key, "tool-1"), None);
        assert_eq!(decode_entry(b"", &key, "tool-1"), None);
    }

    #[test]
    fn corrupt_entry_is_a_miss_and_recompute_rewrites_it() {
        let root = std::env::temp_dir().join(format!("lilac-cache-test-{}-{}", std::process::id(), TMP_COUNTER.fetch_add(1, Ordering::Relaxed)));
        let cfg = test_cfg(root.clone(), "tool-test");
        let key = wavfit_key(b"data");
        // corrupt file at the expected entry path
        std::fs::create_dir_all(root.join("wavfit")).unwrap();
        std::fs::write(entry_path(&root, "wavfit", &key), b"truncated-junk").unwrap();
        assert_eq!(lookup_in(&cfg, "wavfit", &key), None);
        let got = get_or_compute_validated("wavfit", &key, |_| true, || Ok(b"fresh".to_vec())).unwrap();
        assert_eq!(got, b"fresh");
        // In-process config is disabled unless initialized; use store_in/lookup_in directly.
        store_in(&cfg, "wavfit", &key, b"fresh");
        assert_eq!(lookup_in(&cfg, "wavfit", &key), Some(b"fresh".to_vec()));
        let _ = std::fs::remove_dir_all(&root);
    }
}
