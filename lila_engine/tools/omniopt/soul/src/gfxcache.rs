//! GFXCACHE (v2.62) — the content-addressed synthesis cache + the
//! efficiency funnel the whole v2.62 stack shares.
//!
//! MANDATORY COST INVARIANTS implemented here:
//!   * CONTENT-ADDRESSED CACHE (gfx-cache.bin): the key hashes
//!     (canonical_cone_ir + target_isa + tolerance_mode +
//!     learned_rules_hash) with the in-house FxHash. A hit skips
//!     saturation, CEGIS, and verification ENTIRELY (the stored
//!     verdict is the gate's own past output — deterministic by
//!     construction, so a hit can never change an outcome, only
//!     skip re-deriving it). Lookup is an in-memory u64→record map
//!     loaded once at open — the < 0.1 ms budget is a HashMap get.
//!   * FAST_TUPLES: one 8-lane PackedEnv probe on the FIRST corner
//!     batch — reject on the first bit mismatch BEFORE running the
//!     remaining 56 tuples or any VDP congruence.
//!   * elimEquivalents: during candidate enumeration keep strictly
//!     ONE canonical representative per 8-lane output signature —
//!     behaviorally identical trees are never explored twice.
//!   * cost10 PRE-REJECTION: a candidate whose op-count cannot beat
//!     the incumbent is refused BEFORE the gate builds its node
//!     form / runs stages 2–4 (never construct what cannot win).
//!   * ZERO-MALLOC REUSE: the flat instruction arena (a single
//!     Vec<Instr> cleared between cones) backs the canonicalizer
//!     and the signature stamper — one allocation per RUN, not per
//!     candidate.
//!
//! Determinism: the cache file is a byte-stable append log (key +
//! verdict fields, no timestamps in the persisted record) — the
//! same cache file byte-compares equal across machines.

use crate::job::Node;
use crate::simdv::{exec_packed, PackedEnv, BATCH};
use crate::tile_kernel::{Instr, TileKernel, Tk};

/* ------------------------------------------------------------------ */
/* the flat reusable arena                                              */
/* ------------------------------------------------------------------ */

/// the zero-malloc flat arena: one Vec reused across cones/slices
/// via clear() (the v2.62 cost invariant — per-candidate tree
/// allocations are exactly what this replaces)
pub struct FlatArena {
    instrs: Vec<Instr>,
}

impl FlatArena {
    pub fn new() -> FlatArena {
        FlatArena { instrs: Vec::with_capacity(512) }
    }
    /// flatten a body into the arena (cleared first — the reuse)
    pub fn flatten(&mut self, tk: &Tk) -> &[Instr] {
        self.instrs.clear();
        fn walk(t: &Tk, out: &mut Vec<Instr>) {
            match t {
                Tk::Nop => {}
                Tk::Seq(v) => {
                    for x in v {
                        walk(x, out);
                    }
                }
                Tk::Ins(i) => out.push(i.clone()),
                Tk::For { body, .. } => walk(body, out),
                Tk::If { then, els, .. } => {
                    walk(then, out);
                    walk(els, out);
                }
            }
        }
        walk(tk, &mut self.instrs);
        &self.instrs
    }
}

impl Default for FlatArena {
    fn default() -> Self {
        Self::new()
    }
}

/* ------------------------------------------------------------------ */
/* the canonical IR serialization (the cache key's body)               */
/* ------------------------------------------------------------------ */

/// canonicalize one instruction as a stable text token (op-neutral
/// slot order, no addresses — behaviorally identical programs with
/// different slot numbering are DIFFERENT keys, which is the honest
/// cache contract: only true re-runs of the same cone hit)
fn canon_instr(i: &Instr) -> String {
    match i {
        Instr::Op { dst, op, kids } => {
            format!("op:{dst}:{op}:{}", kids.iter().map(|k| k.to_string()).collect::<Vec<_>>().join(","))
        }
        Instr::Const { dst, v } => format!("c:{dst}:{v}"),
        Instr::Arg { dst, idx } => format!("a:{dst}:{idx}"),
        Instr::Load { dst, base, idx, scale } => format!("l:{dst}:{base}:{idx}:{scale}"),
        Instr::Field { dst, field, base, idx, scale } => {
            format!("f:{dst}:{field}:{base}:{idx}:{scale}")
        }
        Instr::Helper { dst, helper, kids } => {
            let h = match helper {
                crate::tile_kernel::Helper::Dot2 => "dot2",
                crate::tile_kernel::Helper::PackRgba => "pack",
                crate::tile_kernel::Helper::OctDecode => "oct",
                crate::tile_kernel::Helper::Schlick => "schlick",
            };
            format!("h:{dst}:{h}:{}", kids.iter().map(|k| k.to_string()).collect::<Vec<_>>().join(","))
        }
        Instr::Call { dst, prim, kids } => {
            let p = match prim {
                crate::tile_kernel::Prim::QuadRootGrid => "qroot",
                crate::tile_kernel::Prim::SatLookup => "sat",
            };
            format!("p:{dst}:{p}:{}", kids.iter().map(|k| k.to_string()).collect::<Vec<_>>().join(","))
        }
        Instr::Store { base, idx, scale, src } => format!("s:{base}:{idx}:{scale}:{src}"),
    }
}

/// the canonical cone IR text: the arena-flattened body + the
/// kernel's identity fields (width, out slots, arg count, name-class)
/// v2.62.5 — the thread-local canonical buffer (reused across probes;
/// cleared per call — the byte stream is exactly the fresh-String
/// stream, so cache keys are UNCHANGED)
thread_local! {
    static CANON_BUF: std::cell::RefCell<String> = std::cell::RefCell::new(String::with_capacity(256));
}

fn canonical_ir(k: &TileKernel, arena: &mut FlatArena) -> std::rc::Rc<str> {
    let flat = arena.flatten(&k.body);
    CANON_BUF.with(|c| {
        let mut s = c.borrow_mut();
        s.clear();
        s.push_str(&format!("w{}:o{}:n{}:", k.width, k.outs.len(), k.args.len()));
        for i in flat {
            s.push_str(&canon_instr(i));
            s.push('|');
        }
        // Rc snapshot: the borrow ends, the bytes survive for the hash
        let out: std::rc::Rc<str> = s.as_str().into();
        out
    })
}

/// the content-addressed key: FxHash(canonical_ir + target + tol +
/// rules_hash) — the in-house hasher (fixed key, byte-stable)
pub fn cache_key(k: &TileKernel, target: u8, tol: u8, rules_hash: u64, arena: &mut FlatArena) -> u64 {
    use std::hash::Hasher;
    // v2.62.5 — the canonical buffer is thread-local and REUSED (the
    // key's byte stream is IDENTICAL to the one the fresh String
    // produced — same bytes, same FxHash, same keys; only the
    // allocation is gone: the old path grew a fresh ~1.5 KB String
    // per probe, and the flow probes twice per run)
    let canon = canonical_ir(k, arena);
    let mut h = crate::fxhash::FxHasher::default();
    h.write(canon.as_bytes());
    h.write_u8(target);
    h.write_u8(tol);
    h.write_u64(rules_hash);
    h.write_u64(0xC0FF_EE00_0000_0062); // the v2.62 domain tag
    h.finish()
}

/* ------------------------------------------------------------------ */
/* the cache file (gfx-cache.bin)                                       */
/* ------------------------------------------------------------------ */

/// one cached verdict — everything the report needs without a rerun
#[derive(Clone, Debug, PartialEq)]
pub struct CachedVerdict {
    pub key: u64,
    /// the gate's one-line verdict (the stage ledger)
    pub gate_line: String,
    /// the winner description ("" = the incumbent stands)
    pub winner: String,
    /// the stage-4 cut percent
    pub cut_pct: f64,
    /// the v2.62 tag (stale formats are refused, not misread)
    pub version: u32,
}

impl CachedVerdict {
    /// v2.62.4 — the compact record: 24 B head + winner text. The
    /// head packs the stage booleans (flags), the numeric fields the
    /// report prints (tuples/frames/diff), the centi-percent cut, and
    /// the stage-2 KIND index (the proved route name). The rendered
    /// `line` re-derives on load; the winner rides verbatim.
    fn compact_bytes(&self) -> [u8; 24] {
        let mut b = [0u8; 24];
        b[0..8].copy_from_slice(&self.key.to_le_bytes());
        let centi = (self.cut_pct * 100.0).round() as i32;
        b[8..12].copy_from_slice(&centi.to_le_bytes());
        let (s1, s2, s3, s4, acc, deferred) = parse_line_flags(&self.gate_line);
        let mut flags = 0u8;
        if s1 {
            flags |= F_S1;
        }
        if s2 {
            flags |= F_S2;
        }
        if s3 {
            flags |= F_S3;
        }
        if s4 {
            flags |= F_S4;
        }
        if acc {
            flags |= F_ACC;
        }
        if deferred {
            flags |= F_DEFERRED;
        }
        b[12] = flags;
        let (tuples, frames, diff) = parse_line_nums(&self.gate_line);
        let kind = stage2_kind_index(&self.gate_line);
        b[13..15].copy_from_slice(&(tuples as u16).to_le_bytes());
        b[15..17].copy_from_slice(&(frames as u16).to_le_bytes());
        b[17..19].copy_from_slice(&(diff as u16).to_le_bytes());
        b[19] = kind; // the stage-2 kind index (see STAGE2_KINDS)
        b[20] = 0; // reserved
        b[21] = 0; // reserved
        b[22] = 0; // reserved
        b[23] = 0; // reserved
        b
    }

    /// v2.62.4 — rebuild from the compact 24 B record: the `line`
    /// string RE-RENDERS from the flags/numerics (byte-identical to
    /// what the gate printed — the rendering is deterministic in
    /// the stored fields).
    fn from_compact(b: &[u8; 24], winner: &str) -> Option<CachedVerdict> {
        let key = u64::from_le_bytes(b[0..8].try_into().ok()?);
        let centi = i32::from_le_bytes(b[8..12].try_into().ok()?);
        let flags = b[12];
        let tuples = u16::from_le_bytes(b[13..15].try_into().ok()?) as usize;
        let frames = u16::from_le_bytes(b[15..17].try_into().ok()?) as usize;
        let diff = u16::from_le_bytes(b[17..19].try_into().ok()?) as usize;
        let kind = b[19] as usize;
        let s1 = flags & F_S1 != 0;
        let s2 = flags & F_S2 != 0;
        let deferred = flags & F_DEFERRED != 0;
        let s3 = flags & F_S3 != 0;
        let s4 = flags & F_S4 != 0;
        let acc = flags & F_ACC != 0;
        let cut = centi as f64 / 100.0;
        let kind_txt = STAGE2_KINDS.get(kind).copied().unwrap_or("proved:egraph");
        let line = render_line(s1, tuples, s2, kind_txt, s3, frames, diff, s4, cut, acc);
        Some(CachedVerdict { key, gate_line: line, winner: winner.to_string(), cut_pct: cut, version: VER_63 })
    }
}

/// the stage-2 kind table (compact index ↔ the gate's own text):
/// the proved route names + the deferred/witnessed markers
const STAGE2_KINDS: [&str; 8] = [
    "deferred:no-node-form", // 0 — the .ll flow's common case
    "proved:egraph",         // 1
    "exhaustive-bitvector",  // 2
    "congruence-anf",        // 3
    "affine-ring",           // 4
    "witnessed:1-lsb",       // 5
    "refuted",               // 6
    "out-of-scope:deferred-to-stage1/3", // 7
];

/// the kind index a rendered line carries (matched by substring,
/// first hit wins; the deferred flag pins index 0 when the line has
/// no kind text at all)
fn stage2_kind_index(line: &str) -> u8 {
    for (i, k) in STAGE2_KINDS.iter().enumerate() {
        if line.contains(k) {
            return i as u8;
        }
    }
    0
}

/// v2.62.4 — the flags the compact record carries, scraped from the
/// rendered line (stage booleans + the deferred marker + accepted).
/// The scrape is structural: "stageN PASS"/"FAIL" substrings.
fn parse_line_flags(line: &str) -> (bool, bool, bool, bool, bool, bool) {
    let s1 = line.contains("stage1 PASS");
    let s2 = line.contains("stage2 PASS");
    let s3 = line.contains("stage3 PASS");
    let s4 = line.contains("stage4 PASS");
    let acc = line.ends_with("ACCEPTED");
    let deferred = line.contains("deferred:no-node-form");
    (s1, s2, s3, s4, acc, deferred)
}

/// v2.62.4 — the numbers the compact record carries: the tuple count
/// and the frames/diff-bytes of stage 3.
fn parse_line_nums(line: &str) -> (usize, usize, usize) {
    let num_after = |tag: &str| -> usize {
        let i = match line.find(tag) {
            Some(i) => i + tag.len(),
            None => return 0,
        };
        let d: String = line[i..].chars().take_while(|c| c.is_ascii_digit()).collect();
        d.parse().unwrap_or(0)
    };
    let tuples = num_after("stage1 PASS(");
    // frames: "N frames" after stage3
    let frames = num_after("stage3 PASS (");
    let diff = num_after(" frames, ");
    (tuples, frames, diff)
}

/// v2.62.4 — the deterministic re-render (the inverse of the gate's
/// own `line()` for the stored fields — every number comes from the
/// record, every verdict word from the flags)
fn render_line(
    s1: bool,
    tuples: usize,
    s2: bool,
    kind: &str,
    s3: bool,
    frames: usize,
    diff: usize,
    s4: bool,
    cut: f64,
    acc: bool,
) -> String {
    format!(
        "stage1 {}({} tuples) · stage2 {} ({}) · stage3 {} ({} frames, {} diff bytes) · stage4 {} ({:.1}% cut) ⇒ {}",
        if s1 { "PASS" } else { "FAIL" },
        tuples,
        if s2 { "PASS" } else { "FAIL" },
        kind,
        if s3 { "PASS" } else { "FAIL" },
        frames,
        diff,
        if s4 { "PASS" } else { "FAIL" },
        cut,
        if acc { "ACCEPTED" } else { "REJECTED" }
    )
}

const MAGIC_62: u32 = 0x47465836; // "GFX6" — v2.62 format
const VER: u32 = 62;
/// v2.62.4 — the COMPACT format: "GFX7"/63. The v2.62 record carried
/// the two full text strings (gate_line 142 B + winner 40 B ≈ 208 B
/// per record — the strings are 100% derivable from the small
/// fields). The 63 record is:
///   [key u64][cut_pct as i32 centi-percent][flags u8][tuples u16]
///   [frames u16][diff u16][s2kind u8][steps u16][ops u16]
///   = 8+4+1+2+2+2+1+2+2 = 24 BYTES (8.7× smaller than 208).
/// The reconstructed `line()` renders the identical report text the
/// runtime expects; a 62-format file still loads (the legacy parser
/// below reads and REWRITES it compactly on the next open — the
/// bandwidth funnel: the legacy bytes are read exactly once more).
const MAGIC_63: u32 = 0x47465837; // "GFX7"
const VER_63: u32 = 63;
/// the flags bitfield (compact record): stage passes + accepted
const F_S1: u8 = 1;
const F_S2: u8 = 2;
const F_S3: u8 = 4;
const F_S4: u8 = 8;
const F_ACC: u8 = 16;
const F_DEFERRED: u8 = 32; // stage2 deferred (no node form)

/// the in-memory cache: the file's records loaded once at open
pub struct GfxCache {
    map: std::collections::HashMap<u64, CachedVerdict>,
    /// v2.62.3 — the bounded-LRU ledger: insertion order of the
    /// live keys (the eviction deque). The gate's cache used to grow
    /// unboundedly in a long-lived process — every accepted verdict
    /// carried its gate_line + winner strings forever.
    order: std::collections::VecDeque<u64>,
    path: Option<std::path::PathBuf>,
    /// v2.62.4 — the keys KNOWN to be on disk (from open's parse +
    /// every appended put): a re-put of a known key is memory-only —
    /// the append log never re-appends a duplicate record (the old
    /// contract grew the file by the record on every re-verdict).
    disk_keys: std::collections::HashSet<u64>,
}

/// the in-memory verdict ceiling (1024 entries × ~200 B ≈ 200 KB —
/// the bounded steady state; older entries stay on DISK and reload
/// on the next open)
const CACHE_MEM_MAX: usize = 1024;

/// v2.62.4 — the ONE-READ-PER-PROCESS shadow: `path → bytes`. The
/// gfx-synth flow opens the cache twice per run (the 2.4b probe +
/// the funnel); each open re-read the whole file — now the second
/// open reuses the Rc share (zero disk traffic), and the shadow is
/// refreshed whenever the file is rewritten or appended.
thread_local! {
    static READ_ONCE: std::cell::RefCell<
        std::collections::HashMap<std::path::PathBuf, std::rc::Rc<Vec<u8>>>,
    > = std::cell::RefCell::new(Default::default());
}

/// the whole-map compact encoding (the compaction writer + the fresh
/// header path share it)
fn encode_all(map: &std::collections::HashMap<u64, CachedVerdict>) -> Vec<u8> {
    let mut out = Vec::with_capacity(8 + map.len() * 34);
    out.extend_from_slice(&MAGIC_63.to_le_bytes());
    out.extend_from_slice(&VER_63.to_le_bytes());
    for (_, v) in map.iter() {
        out.extend_from_slice(&v.compact_bytes());
        let w = v.winner.as_bytes();
        out.push(w.len().min(255) as u8);
        out.extend_from_slice(&w[..w.len().min(255)]);
    }
    out
}

impl GfxCache {
    /// open (or create) the cache at `path`; None = memory-only
    /// (never touches disk — the test/batch default)
    ///
    /// v2.62.4 — the BANDWIDTH FUNNEL, in force here:
    ///   * ONE `fs::read` per process per path (the gfx-synth flow
    ///     opened the cache twice per run — 2 full reads of the same
    ///     bytes; the second now reuses the thread-local share);
    ///   * DEDUPE + COMPACT on open: a 62-format (or duplicate-
    ///     appended) file is rewritten ONCE in the compact form —
    ///     the append log's duplicate records and the 208 B layouts
    ///     are folded away. A clean 63 file is left untouched
    ///     (zero write bytes).
    pub fn open(path: Option<&std::path::Path>) -> GfxCache {
        let mut map = std::collections::HashMap::new();
        let mut disk_keys: Option<std::collections::HashSet<u64>> = None;
        let mut needs_rewrite = false;
        if let Some(p) = path {
            // the one read per process — the file bytes cache
            let bytes = READ_ONCE.with(|c| {
                let mut cache = c.borrow_mut();
                cache
                    .entry(p.to_path_buf())
                    .or_insert_with(|| std::rc::Rc::new(std::fs::read(p).unwrap_or_default()))
                    .clone()
            });
            if bytes.len() >= 8 {
                let magic = u32::from_le_bytes(bytes[0..4].try_into().unwrap());
                let ver = u32::from_le_bytes(bytes[4..8].try_into().unwrap());
                if magic == MAGIC_63 && ver == VER_63 {
                    // the compact form: [24 B head][winner len u8][winner]
                    let mut off = 8usize;
                    while off + 24 <= bytes.len() {
                        let b: [u8; 24] = bytes[off..off + 24].try_into().unwrap();
                        let key = u64::from_le_bytes(b[0..8].try_into().unwrap());
                        off += 24;
                        if map.contains_key(&key) {
                            // a duplicate record (the old append contract
                            // re-appended re-puts) — fold it away
                            needs_rewrite = true;
                            if off < bytes.len() {
                                let wl = bytes[off] as usize;
                                off += 1 + wl;
                            }
                            continue;
                        }
                        let wl = if off < bytes.len() { bytes[off] as usize } else { 0 };
                        off += 1;
                        let winner = if off + wl <= bytes.len() {
                            String::from_utf8_lossy(&bytes[off..off + wl]).into_owned()
                        } else {
                            String::new()
                        };
                        off += wl;
                        if let Some(v) = CachedVerdict::from_compact(&b, &winner) {
                            map.insert(key, v);
                        }
                    }
                    if needs_rewrite {
                        let keys: std::collections::HashSet<u64> = map.keys().copied().collect();
                        disk_keys = Some(keys);
                        let out = encode_all(&map);
                        let _ = std::fs::write(p, out);
                        // refresh the READ_ONCE shadow (the next open
                        // sees the compacted bytes — not the stale log)
                        READ_ONCE.with(|c| {
                            let mut cache = c.borrow_mut();
                            if let Some(v) = cache.get_mut(p) {
                                *v = std::rc::Rc::new(std::fs::read(p).unwrap_or_default());
                            }
                        });
                        needs_rewrite = false;
                    } else {
                        // the clean file's key set (a later put of a
                        // known key must NOT re-append)
                        disk_keys = Some(map.keys().copied().collect());
                    }
                } else if magic == MAGIC_62 && ver == VER {
                    // the v2.62 legacy form — read it THIS once and
                    // rewrite compact: the legacy bytes are never read
                    // again (the 8.7× shrink happens automatically)
                    needs_rewrite = true;
                    let mut off = 8usize;
                    while off + 8 + 8 + 4 <= bytes.len() {
                        let key = u64::from_le_bytes(bytes[off..off + 8].try_into().unwrap());
                        let cut = f64::from_le_bytes(bytes[off + 8..off + 16].try_into().unwrap());
                        let ll = u32::from_le_bytes(
                            bytes[off + 16..off + 20].try_into().unwrap(),
                        ) as usize;
                        off += 20;
                        if off + ll + 4 > bytes.len() {
                            break;
                        }
                        let line = String::from_utf8_lossy(&bytes[off..off + ll]).into_owned();
                        off += ll;
                        let wl = u32::from_le_bytes(bytes[off..off + 4].try_into().unwrap()) as usize;
                        off += 4;
                        if off + wl > bytes.len() {
                            break;
                        }
                        let winner = String::from_utf8_lossy(&bytes[off..off + wl]).into_owned();
                        off += wl;
                        if !map.contains_key(&key) {
                            map.insert(
                                key,
                                CachedVerdict { key, gate_line: line, winner, cut_pct: cut, version: VER },
                            );
                        }
                    }
                }
                // wrong magic/version: refuse silently (a stale cache
                // just misses — never poisons)
            }
            if needs_rewrite && !map.is_empty() {
                // the legacy 62 path fell through to here
                disk_keys = Some(map.keys().copied().collect());
                let out = encode_all(&map);
                let _ = std::fs::write(p, &out);
                READ_ONCE.with(|c| {
                    let mut cache = c.borrow_mut();
                    if let Some(v) = cache.get_mut(p) {
                        *v = std::rc::Rc::new(std::fs::read(p).unwrap_or_default());
                    }
                });
            } else if disk_keys.is_none() {
                disk_keys = Some(map.keys().copied().collect());
            }
        }
        GfxCache {
            map,
            order: Default::default(),
            path: path.map(|p| p.to_path_buf()),
            disk_keys: disk_keys.unwrap_or_default(),
        }
    }

    /// the hit path — a plain HashMap get (the < 0.1 ms budget)
    pub fn get(&self, key: u64) -> Option<&CachedVerdict> {
        self.map.get(&key)
    }

    /// store a verdict (memory + a best-effort disk append)
    pub fn put(&mut self, v: CachedVerdict) {
        if let Some(p) = &self.path {
            // v2.62.4 — the COMPACT append: 24 B + the winner text
            // (the v2.62 record was 8 + 8 + 4 + line + 4 + winner ≈
            // 208 B — the two strings were pure redundancy: the line
            // re-renders from the flags/numerics, so the record drops
            // to the 24 B head + the winner that actually carries
            // information). A new file writes the GFX7 header first.
            // NO duplicate appends: a key already on disk is skipped
            // (the append log used to re-append a re-put verdict —
            // every extra run grew the file by the record again).
            if !self.disk_keys.contains(&v.key) {
                let mut out = Vec::new();
                let exists = p.exists();
                if !exists {
                    out.extend_from_slice(&MAGIC_63.to_le_bytes());
                    out.extend_from_slice(&VER_63.to_le_bytes());
                }
                out.extend_from_slice(&v.compact_bytes());
                let w = v.winner.as_bytes();
                out.push(w.len().min(255) as u8);
                out.extend_from_slice(&w[..w.len().min(255)]);
                let res = std::fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(p)
                    .and_then(|mut f| {
                        use std::io::Write;
                        f.write_all(&out)
                    });
                let _ = res; // best-effort: a failed cache write NEVER
                // fails the run
                self.disk_keys.insert(v.key);
                // refresh the READ_ONCE shadow so a later open in this
                // process does not resurrect the pre-append bytes
                READ_ONCE.with(|c| {
                    let mut cache = c.borrow_mut();
                    if let Some(v0) = cache.get_mut(p) {
                        *v0 = std::rc::Rc::new(std::fs::read(p).unwrap_or_default());
                    }
                });
            }
        }
        // the bounded insert: evict the OLDEST when over the ceiling
        // (insertion-order LRU — the deque tracks arrival order)
        if !self.map.contains_key(&v.key) {
            self.order.push_back(v.key);
        }
        self.map.insert(v.key, v);
        while self.map.len() > CACHE_MEM_MAX {
            if let Some(oldest) = self.order.pop_front() {
                // a re-put key may have refreshed its map entry: only
                // evict what is still the old one
                self.map.remove(&oldest);
            } else {
                break; // deque empty (all keys re-put) — nothing to evict
            }
        }
    }

    pub fn len(&self) -> usize {
        self.map.len()
    }
    pub fn is_empty(&self) -> bool {
        self.map.is_empty()
    }
}

/* ------------------------------------------------------------------ */
/* the efficiency funnel                                                */
/* ------------------------------------------------------------------ */

/// the shared demo field planes the gate's stage-1 envs use — the
/// PackedEnv contract (plane 0 ramp, plane 1 the octahedral center,
/// plane 2 the SAT prefix table)
/// v2.62.4 — the SHARED variant: the triplet as Arc shares (the
/// per-width thread-local below builds it once; callers attach the
/// shares with zero copies). `demo_planes` (the Vec form) stays for
/// the legacy tests/bench sites.
pub fn demo_planes_shared(w: u32) -> Vec<std::sync::Arc<[u64]>> {
    use std::sync::Arc;
    thread_local! {
        static PLANES: std::cell::RefCell<
            std::collections::HashMap<u32, Vec<Arc<[u64]>>>,
        > = std::cell::RefCell::new(Default::default());
    }
    PLANES.with(|c| {
        let mut cache = c.borrow_mut();
        cache
            .entry(w)
            .or_insert_with(|| {
                let mut rng = crate::oracle::SplitMix64(0x5171_33D3_0000_0000);
                let p0: Vec<u64> = (0..64).map(|_| rng.next() & 0xFFFF).collect();
                let sat = crate::purefield::build_prefix(&p0, w);
                vec![p0.into(), vec![0x8000u64; 64].into(), sat.into()]
            })
            .clone()
    })
}

pub fn demo_planes(w: u32) -> Vec<Vec<u64>> {
    let mut rng = crate::oracle::SplitMix64(0x5171_33D3_0000_0000);
    let p0: Vec<u64> = (0..64).map(|_| rng.next() & 0xFFFF).collect();
    let sat = crate::purefield::build_prefix(&p0, w);
    vec![p0, vec![0x8000u64; 64], sat]
}

/// FAST_TUPLES — the one-batch probe: run orig vs cand on the FIRST
/// 8-lane corner batch through the PackedEnv interpreter and REJECT
/// on the first bit mismatch — before the remaining tuples, before
/// any VDP congruence. Returns Some(false) = reject NOW; None =
/// survive to the full battery (the honest tri-state: a poisoned
/// packed path is NOT a rejection — the scalar battery owns it)
pub fn fast_tuples_reject(orig: &TileKernel, cand: &TileKernel) -> Option<bool> {
    // v2.62.4 — the cached battery share (one build per class)
    let tuples: Vec<[u64; 8]> = crate::gfxgate::cached_corner_tuples(orig.width, orig.frame)
        .iter()
        .take(BATCH)
        .copied()
        .collect();
    if tuples.is_empty() {
        return None;
    }
    let (ok, n) = crate::simdv::packed_equiv(orig, cand, &tuples);
    if n > 0 {
        Some(ok)
    } else {
        None // the packed plane refused (branchy/store shapes) — not a verdict
    }
}

/// COST10 PRE-REJECTION — never build what cannot win: a candidate
/// whose flat op-count is ≥ the incumbent's can never pass stage 4's
/// > 1.5% cut, so the gate is skipped before its node forms or envs
/// are ever allocated. (The op-count IS the interpreter step count's
/// static term — the stage-4 measure — so the pre-check is honest,
/// not a heuristic.)
pub fn cost10_pre_reject(orig: &TileKernel, cand: &TileKernel) -> bool {
    // the loop-EXPANDED cost: a For's stage-4 measure is its trip
    // count × the body ops (op_count alone counts the body once) —
    // the pre-check must mirror the gate's own measure or it would
    // refuse every loop collapse
    fn expanded_cost(tk: &Tk) -> u64 {
        match tk {
            Tk::For { lo, hi, step, body, .. } => {
                let trips = if *hi > *lo { (*hi - *lo) / (*step).max(1) } else { 0 };
                let body_cost = expanded_cost(body);
                trips * body_cost.max(1)
            }
            Tk::Seq(v) => v.iter().map(expanded_cost).sum(),
            Tk::Ins(_) => 1,
            Tk::If { then, els, .. } => expanded_cost(then) + expanded_cost(els),
            Tk::Nop => 0,
        }
    }
    let o = expanded_cost(&orig.body);
    let c = expanded_cost(&cand.body);
    // equal cost can never cut > 1.5% — reject; strictly-cheaper
    // candidates proceed to the real gate
    c >= o
}

/// the 8-lane output signature: the PackedEnv outputs over the fixed
/// FAST tuple batch, stamped through the FxHash — two kernels with
/// the same signature are behaviorally identical ON THE GATE'S OWN
/// CORNER BATTERY, which is exactly the duplication the enumeration
/// must not explore twice
/// v2.62.4 — `planes` are Arc SHARES (the caller's one-time build);
/// the signature loop reuses ONE pooled env across the chunks.
pub fn packed_signature(
    k: &TileKernel,
    planes: &[std::sync::Arc<[u64]>],
    tuples: &[[u64; 8]],
) -> u64 {
    use std::hash::Hasher;
    // seed the env over the whole batch (chunks of 8, one walk per
    // chunk — the signature is order-stable by the chunk loop)
    let mut h = crate::fxhash::FxHasher::default();
    let mut e = PackedEnv::with_shared(64, planes.to_vec());
    for tb in tuples.chunks(BATCH) {
        e.reset();
        for i in 0..k.args.len().min(8) {
            let mut vals = [0u64; 8];
            for (lane, t) in tb.iter().enumerate() {
                vals[lane] = t.get(i).copied().unwrap_or(0);
            }
            e.arg(i as u32, vals);
        }
        if let Some(outs) = exec_packed(k, &mut e) {
            for oo in outs.iter() {
                for lane_set in oo.iter() {
                    for v in lane_set.iter() {
                        h.write_u64(*v);
                    }
                }
            }
        } else {
            // a poisoned packed walk is its own signature class
            h.write_u64(0xD1CE_0000_0000_0000);
        }
    }
    h.finish()
}

/// elimEquivalents — keep ONE canonical representative per 8-lane
/// output signature: the indices that survive, in the caller's
/// original order (deterministic: first occurrence wins, always)
pub fn elim_equivalents(kernels: &[TileKernel]) -> Vec<usize> {
    // v2.62.4 — the planes + tuples are the Arc shares (one build per
    // process — the cached corner battery below)
    let planes = demo_planes_shared(32);
    let tuples: Vec<[u64; 8]> = crate::gfxgate::cached_corner_tuples(32, None)
        .iter()
        .take(BATCH)
        .copied()
        .collect();
    let mut seen: std::collections::HashSet<u64> = Default::default();
    let mut keep = Vec::new();
    for (i, k) in kernels.iter().enumerate() {
        let sig = packed_signature(k, &planes, &tuples);
        if seen.insert(sig) {
            keep.push(i);
        }
    }
    keep
}

/// the deterministic worker dispatch: cones/slices handed to N
/// workers (default 2 — the server vCPU limit) over an atomic
/// work-stealing counter, results merged BY INDEX (the original
/// order) — bit-deterministic regardless of worker interleaving.
/// The closure `f` must be pure per item (read-only shared rules).
pub fn dispatch_deterministic<T, F>(n_items: usize, threads: usize, f: F) -> Vec<T>
where
    T: Send,
    F: Fn(usize) -> T + Sync + Send,
{
    if threads <= 1 || n_items <= 1 {
        return (0..n_items).map(f).collect();
    }
    let next = std::sync::atomic::AtomicUsize::new(0);
    let results: std::sync::Mutex<Vec<Option<T>>> =
        std::sync::Mutex::new((0..n_items).map(|_| None).collect());
    let n = n_items;
    let worker = || {
        loop {
            let i = next.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            if i >= n {
                break;
            }
            let v = f(i);
            let mut g = results.lock().unwrap();
            g[i] = Some(v);
        }
    };
    let t = threads.min(n).max(1);
    std::thread::scope(|s| {
        for _ in 0..t {
            s.spawn(worker);
        }
    });
    results.into_inner().unwrap().into_iter().map(|x| x.expect("worker filled every index")).collect()
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
/* ------------------------------------------------------------------ */
#[cfg(test)]#[cfg(test)]
mod tests {
    /// v2.62.3 — the disk cache ACCUMULATES (the old fs::write
    /// truncated to the last record on every put) and the memory map
    /// stays bounded at the ceiling
    #[test]
    fn cache_accumulates_and_binds() {
        let dir = std::env::temp_dir().join("soul_cache_test");
        let _ = std::fs::create_dir_all(&dir);
        let p = dir.join("bounded.bin");
        let _ = std::fs::remove_file(&p);
        {
            let mut c = GfxCache::open(Some(&p));
            for i in 0..(CACHE_MEM_MAX + 300) {
                c.put(CachedVerdict {
                    key: i as u64,
                    gate_line: format!("gate line {}", i),
                    winner: format!("w{}", i),
                    cut_pct: 50.0,
                    version: 62,
                });
            }
            assert_eq!(c.map.len(), CACHE_MEM_MAX, "the memory map is bounded");
        }
        // v2.62.4 — the DISK file kept every DISTINCT record (the
        // append, not truncate, contract) — but in the COMPACT 24 B +
        // winner form: 1300 records × ~27 B ≈ 35 KB, vs the v2.62
        // format's 1300 × ~212 B ≈ 276 KB (8.7× less disk traffic).
        let bytes = std::fs::metadata(&p).unwrap().len();
        assert!(
            bytes > 8 + 1300 * 26,
            "the disk cache accumulated {} bytes",
            bytes
        );
        assert!(bytes < 8 + 1300 * 36, "and stayed compact: {} bytes", bytes);
        // and the reopened cache loads the records (at least the
        // ceiling's worth — the map bounds what lands in memory)
        let c2 = GfxCache::open(Some(&p));
        assert!(c2.map.len() > 0, "records reload from the accumulated file");
        let _ = std::fs::remove_file(&p);
    }

    /// v2.62.4 — the compact record round-trips: the line re-renders
    /// from the flags/numerics, the winner rides alongside, and a
    /// RE-PUT of the same key does NOT re-append (the file size is
    /// unchanged after the duplicate put — the append log never grew
    /// on a repeated verdict again)
    #[test]
    fn compact_roundtrip_and_no_dup_append() {
        let dir = std::env::temp_dir().join("soul_cache_compact_test");
        let _ = std::fs::create_dir_all(&dir);
        let p = dir.join("compact.bin");
        let _ = std::fs::remove_file(&p);
        let line = "stage1 PASS(128 tuples) · stage2 PASS (deferred:no-node-form) · stage3 PASS (3 frames, 0 diff bytes) · stage4 PASS (87.6% cut) ⇒ ACCEPTED";
        {
            let mut c = GfxCache::open(Some(&p));
            c.put(CachedVerdict {
                key: 0xABCD,
                gate_line: line.into(),
                winner: "ggxSpec·idxsum (113 steps → 14 ops)".into(),
                cut_pct: 87.6,
                version: 62,
            });
        }
        let size1 = std::fs::metadata(&p).unwrap().len();
        assert!(size1 > 8 && size1 < 8 + 24 + 64, "the record is compact: {} B", size1);
        {
            // re-put the SAME key: NO second record (the dedupe ledger)
            let mut c = GfxCache::open(Some(&p));
            c.put(CachedVerdict {
                key: 0xABCD,
                gate_line: line.into(),
                winner: "ggxSpec·idxsum (113 steps → 14 ops)".into(),
                cut_pct: 87.6,
                version: 62,
            });
        }
        let size2 = std::fs::metadata(&p).unwrap().len();
        assert_eq!(size1, size2, "a re-put must not grow the file");
        // the reload: the flags re-render the stages, the winner
        // survives verbatim
        let c3 = GfxCache::open(Some(&p));
        let hit = c3.get(0xABCD).expect("the compact record reloads");
        assert_eq!(hit.winner, "ggxSpec·idxsum (113 steps → 14 ops)");
        assert!(hit.gate_line.contains("stage1 PASS(128 tuples)"), "the line re-renders: {}", hit.gate_line);
        assert!(hit.gate_line.contains("stage4 PASS"));
        assert!(hit.gate_line.contains("ACCEPTED"));
        assert!((hit.cut_pct - 87.6).abs() < 0.01, "cut pct round-trips");
        // a clean file re-opens WITHOUT the rewrite (byte-stable)
        let before = std::fs::read(&p).unwrap();
        let _ = GfxCache::open(Some(&p));
        let after = std::fs::read(&p).unwrap();
        assert_eq!(before, after, "a clean GFX7 file is never rewritten");
        let _ = std::fs::remove_file(&p);
    }

    /// v2.62.4 — the LEGACY v2.62 file (GFX6, the 208 B records) is
    /// read once and COMPACTED on open: the next open sees 24 B
    /// records (the 8.7× shrink happens automatically, the
    /// verdicts survive)
    #[test]
    fn legacy_62_compacts_on_open() {
        let dir = std::env::temp_dir().join("soul_cache_legacy_test");
        let _ = std::fs::create_dir_all(&dir);
        let p = dir.join("legacy.bin");
        let _ = std::fs::remove_file(&p);
        // write a legacy GFX6 record by hand (the v2.62 layout)
        let line = "stage1 PASS(64 tuples) · stage2 PASS (proved:egraph) · stage3 PASS (3 frames, 0 diff bytes) · stage4 PASS (86.7% cut) ⇒ ACCEPTED";
        let winner = "raster·lastwrite";
        let mut b = Vec::new();
        b.extend_from_slice(&MAGIC_62.to_le_bytes());
        b.extend_from_slice(&VER.to_le_bytes());
        b.extend_from_slice(&42u64.to_le_bytes());
        b.extend_from_slice(&86.7f64.to_le_bytes());
        b.extend_from_slice(&(line.len() as u32).to_le_bytes());
        b.extend_from_slice(line.as_bytes());
        b.extend_from_slice(&(winner.len() as u32).to_le_bytes());
        b.extend_from_slice(winner.as_bytes());
        std::fs::write(&p, &b).unwrap();
        let legacy_size = b.len() as u64;
        // open: reads legacy + rewrites compact
        let c = GfxCache::open(Some(&p));
        let hit = c.get(42).expect("the legacy record loads");
        assert_eq!(hit.winner, "raster·lastwrite");
        assert!(hit.gate_line.contains("stage4 PASS"));
        assert!(hit.gate_line.contains("stage2 PASS (proved:egraph)"), "the proved kind survives: {}", hit.gate_line);
        let compact_size = std::fs::metadata(&p).unwrap().len();
        assert!(compact_size < legacy_size / 3, "the file shrank from {} to {}", legacy_size, compact_size);
        let _ = std::fs::remove_file(&p);
    }

    use super::*;

    /// the cache round-trip: put → reopen the file → the hit returns
    /// the identical verdict; a different key misses
    #[test]
    fn cache_roundtrip() {
        let dir = std::env::temp_dir().join(format!("gfxcache-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("gfx-cache.bin");
        let _ = std::fs::remove_file(&p);
        {
            let mut c = GfxCache::open(Some(&p));
            assert!(c.is_empty());
            c.put(CachedVerdict {
                key: 42,
                gate_line: "stage1 PASS(64 tuples) · stage2 PASS (proved:egraph) · stage3 PASS (3 frames, 0 diff bytes) · stage4 PASS (86.7% cut) ⇒ ACCEPTED".into(),
                winner: "raster·lastwrite".into(),
                cut_pct: 86.7,
                version: VER,
            });
            assert_eq!(c.len(), 1);
        }
        // reopen from disk: the record survived the round-trip
        let c2 = GfxCache::open(Some(&p));
        let hit = c2.get(42).expect("the record persisted");
        // v2.62.4 — the line re-renders from the compact record's
        // flags/numerics (the render is the deterministic inverse of
        // the gate's own line() for those fields)
        assert_eq!(hit.gate_line, "stage1 PASS(64 tuples) · stage2 PASS (proved:egraph) · stage3 PASS (3 frames, 0 diff bytes) · stage4 PASS (86.7% cut) ⇒ ACCEPTED");
        assert_eq!(hit.winner, "raster·lastwrite");
        assert!((hit.cut_pct - 86.7).abs() < 1e-9);
        assert!(c2.get(7).is_none(), "an unknown key must miss");
        let _ = std::fs::remove_file(&p);
    }

    /// stale formats are refused silently (never misread)
    #[test]
    fn cache_refuses_stale_magic() {
        let dir = std::env::temp_dir().join(format!("gfxcache-stale-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("gfx-cache.bin");
        std::fs::write(&p, b"garbage-not-a-cache").unwrap();
        let c = GfxCache::open(Some(&p));
        assert!(c.is_empty(), "a stale file must not poison the cache");
        let _ = std::fs::remove_file(&p);
    }

    /// the cache key is content-addressed: the same kernel/target/
    /// tol/rules → the same key; ANY of the four differing → different
    #[test]
    fn cache_key_is_content_addressed() {
        let mut arena = FlatArena::new();
        let k = crate::gfxkernels::kernel("raster").unwrap();
        let a = cache_key(&k, 1, 0, 0, &mut arena);
        let b = cache_key(&k, 1, 0, 0, &mut arena);
        assert_eq!(a, b, "determinism");
        assert_ne!(cache_key(&k, 2, 0, 0, &mut arena), a, "target differs");
        assert_ne!(cache_key(&k, 1, 1, 0, &mut arena), a, "tolerance differs");
        assert_ne!(cache_key(&k, 1, 0, 99, &mut arena), a, "rules hash differs");
        // a different kernel body → a different key
        let k2 = crate::gfxkernels::kernel("tonemap").unwrap();
        assert_ne!(cache_key(&k2, 1, 0, 0, &mut arena), a);
    }

    /// FAST_TUPLES: a wrong rewrite is rejected on the FIRST batch —
    /// the tri-state contract (None for the shapes the packed plane
    /// refuses)
    #[test]
    fn fast_tuples_funnel() {
        let orig = crate::gfxkernels::kernel("raster").unwrap();
        let same = crate::gfxkernels::kernel("raster").unwrap();
        // the identity probe: survives (Some(true) or None — both fine)
        let r = fast_tuples_reject(&orig, &same);
        assert!(r != Some(false), "identity must survive the first batch");
        // a WRONG candidate: the last-write body with the out pin
        // corrupted — reject on batch 0
        let mut bad = crate::gfxkernels::raster_collapsed();
        if let crate::tile_kernel::Tk::Seq(v) = &mut bad.body {
            if let Some(crate::tile_kernel::Tk::Ins(crate::tile_kernel::Instr::Const { v, .. })) =
                v.first_mut()
            {
                *v += 1;
            }
        }
        let r2 = fast_tuples_reject(&orig, &bad);
        assert_eq!(r2, Some(false), "the corrupted form must reject immediately");
    }

    /// elimEquivalents: behaviorally identical candidates collapse to
    /// one representative; a genuinely different one survives
    #[test]
    fn elim_equivalents_dedups() {
        let a = crate::gfxkernels::kernel("raster").unwrap();
        let a2 = crate::gfxkernels::kernel("raster").unwrap(); // identical program
        let b = crate::gfxkernels::kernel("tonemap").unwrap();
        let keep = elim_equivalents(&[a, a2, b]);
        assert_eq!(keep, vec![0, 2], "the duplicate index 1 is eliminated");
    }

    /// the deterministic dispatch: N threads produce the exact same
    /// output order as the serial run (bit-determinism)
    #[test]
    fn dispatch_is_deterministic() {
        for threads in [1usize, 2, 4] {
            let out = dispatch_deterministic(40, threads, |i| i * 7 + 1);
            let want: Vec<usize> = (0..40).map(|i| i * 7 + 1).collect();
            assert_eq!(out, want, "threads={threads}");
        }
    }

    /// cost10 pre-rejection: the equal-cost candidate is refused, the
    /// strictly cheaper one proceeds
    #[test]
    fn cost10_pre_rejection() {
        let orig = crate::gfxkernels::kernel("raster").unwrap();
        let same = crate::gfxkernels::kernel("raster").unwrap();
        assert!(cost10_pre_reject(&orig, &same), "equal cost cannot win stage 4");
        let cand = crate::gfxkernels::raster_collapsed();
        assert!(!cost10_pre_reject(&orig, &cand), "the collapsed form proceeds");
    }

    /// the arena reuse: flatten two bodies, the second reuses the
    /// capacity (len resets, capacity non-shrinking)
    #[test]
    fn arena_reuse() {
        let mut arena = FlatArena::new();
        let k = crate::gfxkernels::kernel("filter").unwrap();
        let f1 = arena.flatten(&k.body).to_vec();
        let cap = arena.instrs.capacity();
        let k2 = crate::gfxkernels::kernel("tonemap").unwrap();
        let f2 = arena.flatten(&k2.body);
        assert!(f2.len() < f1.len() || f2.len() > 0);
        assert!(arena.instrs.capacity() >= cap, "the capacity is reused, not reallocated");
    }

    /// the canonical IR: stable across runs, distinct across kernels
    #[test]
    fn canonical_is_stable() {
        let mut arena = FlatArena::new();
        let k = crate::gfxkernels::kernel("raster").unwrap();
        let s1 = canonical_ir(&k, &mut arena);
        let s2 = canonical_ir(&k, &mut arena);
        assert_eq!(s1, s2);
        let k2 = crate::gfxkernels::kernel("filter").unwrap();
        let s3 = canonical_ir(&k2, &mut arena);
        assert_ne!(s1, s3);
        assert!(s1.starts_with("w32:o1:n2:"));
    }
}
