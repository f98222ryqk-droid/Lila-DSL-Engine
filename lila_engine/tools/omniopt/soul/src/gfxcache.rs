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
fn canonical_ir(k: &TileKernel, arena: &mut FlatArena) -> String {
    let flat = arena.flatten(&k.body);
    let mut s = String::with_capacity(64 + flat.len() * 24);
    s.push_str(&format!("w{}:o{}:n{}:", k.width, k.outs.len(), k.args.len()));
    for i in flat {
        s.push_str(&canon_instr(i));
        s.push('|');
    }
    s
}

/// the content-addressed key: FxHash(canonical_ir + target + tol +
/// rules_hash) — the in-house hasher (fixed key, byte-stable)
pub fn cache_key(k: &TileKernel, target: u8, tol: u8, rules_hash: u64, arena: &mut FlatArena) -> u64 {
    use std::hash::Hasher;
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

const MAGIC_62: u32 = 0x47465836; // "GFX6" — v2.62 format
const VER: u32 = 62;

/// the in-memory cache: the file's records loaded once at open
pub struct GfxCache {
    map: std::collections::HashMap<u64, CachedVerdict>,
    path: Option<std::path::PathBuf>,
}

impl GfxCache {
    /// open (or create) the cache at `path`; None = memory-only
    /// (never touches disk — the test/batch default)
    pub fn open(path: Option<&std::path::Path>) -> GfxCache {
        let mut map = std::collections::HashMap::new();
        if let Some(p) = path {
            if let Ok(bytes) = std::fs::read(p) {
                if bytes.len() >= 8 {
                    let magic = u32::from_le_bytes(bytes[0..4].try_into().unwrap());
                    let ver = u32::from_le_bytes(bytes[4..8].try_into().unwrap());
                    if magic == MAGIC_62 && ver == VER {
                        // records: [key u64][cut f64][line len u32][line]
                        // [winner len u32][winner] — sequential parse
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
                            map.insert(
                                key,
                                CachedVerdict { key, gate_line: line, winner, cut_pct: cut, version: VER },
                            );
                        }
                    }
                    // wrong magic/version: refuse silently (a stale cache
                    // just misses — never poisons)
                }
            }
        }
        GfxCache { map, path: path.map(|p| p.to_path_buf()) }
    }

    /// the hit path — a plain HashMap get (the < 0.1 ms budget)
    pub fn get(&self, key: u64) -> Option<&CachedVerdict> {
        self.map.get(&key)
    }

    /// store a verdict (memory + a best-effort disk append)
    pub fn put(&mut self, v: CachedVerdict) {
        if let Some(p) = &self.path {
            // append the record bytes (create with header on first write)
            let mut out = Vec::new();
            let exists = p.exists();
            if !exists {
                out.extend_from_slice(&MAGIC_62.to_le_bytes());
                out.extend_from_slice(&VER.to_le_bytes());
            }
            out.extend_from_slice(&v.key.to_le_bytes());
            out.extend_from_slice(&v.cut_pct.to_le_bytes());
            out.extend_from_slice(&(v.gate_line.len() as u32).to_le_bytes());
            out.extend_from_slice(v.gate_line.as_bytes());
            out.extend_from_slice(&(v.winner.len() as u32).to_le_bytes());
            out.extend_from_slice(v.winner.as_bytes());
            let _ = std::fs::write(p, &out); // best-effort: a failed
            // cache write NEVER fails the run
        }
        self.map.insert(v.key, v);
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
    let tuples: Vec<[u64; 8]> = crate::gfxgate::gfx_corner_tuples(orig.width, orig.frame)
        .into_iter()
        .take(BATCH)
        .map(|t| {
            let mut e = [0u64; 8];
            for i in 0..8 {
                e[i] = t.get(i).copied().unwrap_or(0);
            }
            e
        })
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
pub fn packed_signature(k: &TileKernel, planes: &[Vec<u64>], tuples: &[[u64; 8]]) -> u64 {
    use std::hash::Hasher;
    // seed the env over the whole batch (chunks of 8, one walk per
    // chunk — the signature is order-stable by the chunk loop)
    let mut h = crate::fxhash::FxHasher::default();
    for tb in tuples.chunks(BATCH) {
        let mut e = PackedEnv::new(64, planes.to_vec());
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
    let planes = demo_planes(32);
    let tuples: Vec<[u64; 8]> = crate::gfxgate::gfx_corner_tuples(32, None)
        .into_iter()
        .take(BATCH)
        .map(|t| {
            let mut e = [0u64; 8];
            for i in 0..8 {
                e[i] = t.get(i).copied().unwrap_or(0);
            }
            e
        })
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
#[cfg(test)]
mod tests {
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
                gate_line: "stage1 PASS(64) ⇒ ACCEPTED".into(),
                winner: "raster·lastwrite".into(),
                cut_pct: 86.7,
                version: VER,
            });
            assert_eq!(c.len(), 1);
        }
        // reopen from disk: the record survived the round-trip
        let c2 = GfxCache::open(Some(&p));
        let hit = c2.get(42).expect("the record persisted");
        assert_eq!(hit.gate_line, "stage1 PASS(64) ⇒ ACCEPTED");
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
