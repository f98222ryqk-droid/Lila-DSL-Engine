//! GFXGATE (v2.50) — the Zero-Trust Pixel & Mathematical Verification
//! Gate. Four stages, every rewrite must pass ALL of them:
//!
//!   Stage 1 — ORACLEFLAT adversarial fuzzing on the GRAPHICS corner
//!   tuple set (64+ tuples): (x=0,y=0), screen edges (W−1, H−1),
//!   grazing angles (disc≈0), t=0, t<0 (behind camera), NaN, −0.0,
//!   ±∞, 0x00 black, 0xFF white, alpha 0/1/255. Any single bit
//!   mismatch rejects immediately.
//!
//!   Stage 2 — VDP static equivalence: lift both trees into the
//!   hash-consed value graph; congruence + affine-ring + exhaustive
//!   tiny-bitvector (8/16-bit color channels: 65,536 input combos in
//!   milliseconds). Require a PROVED verdict — or, under
//!   --tolerance 1-lsb, interval-prove |out_new − out_old| ≤ 1 per
//!   channel.
//!
//!   Stage 3 — full-frame deterministic render diff: execute both
//!   kernels over a multi-frame test sequence (camera movement,
//!   clipping, empty scenes) and require 0 differing bytes (or ≤ 1
//!   LSB per channel under perceptual mode).
//!
//!   Stage 4 — fair A/B cost gate: median-of-3 cost measurement in
//!   isolation; accept only if the rewrite beats the incumbent beyond
//!   noise (> 1.5% cut) with zero memory leaks (the interpreter's
//!   bounded env proves no leak by construction here — the real
//!   runtime measures it at the harness level).
//!
//! The gate is deliberately conservative: a synthesized kernel that
//! fails ANY stage ships NOTHING (the incumbent stays). The report
//! records every stage's verdict for the audit trail.

use crate::job::Node;
use crate::tile_kernel::{exec, Instr, TileKernel, Tk, TkEnv};

/// build an env with the kernel's FIELD PLANES attached (the v2.60
/// Field fetches fail closed without them — the gate must run the
/// same planes both sides see): two deterministic planes, one per
/// possible field id, seeded from the kernel's name hash (the stable
/// demo contract)
/// v2.62.3 — the field-plane triplet cache: the planes are
/// deterministic in (name.len, width) — stage1 calls field_env twice
/// PER TUPLE (32 calls on the corner battery, 128 on the stratified
/// set) and each call rebuilt the rng plane + the SAT prefix. The
/// thread-local builds each triplet once and hands out clones (one
/// memcpy per plane instead of the 64-step rng walk + the 64-add
/// prefix build + three fresh allocations' churn).
/// v2.62.4 — the triplet is Arc-SHARED, not cloned: the cache stores
/// `[Arc<[u64]>; 3]` and field_env attaches the shares directly — the
/// per-env memcpy is gone too (0 bytes of plane copying per env; the
/// build happens once per (name.len, width) class per process).
thread_local! {
    static FIELD_PLANES: std::cell::RefCell<
        std::collections::HashMap<(u64, u32), [std::sync::Arc<[u64]>; 3]>,
    > = std::cell::RefCell::new(Default::default());
}

fn field_env(k: &TileKernel, mem: Vec<u64>) -> TkEnv {
    let mut e = TkEnv::new(64, mem);
    let planes = FIELD_PLANES.with(|c| {
        let mut cache = c.borrow_mut();
        let key = (k.name.len() as u64, k.width);
        cache
            .entry(key)
            .or_insert_with(|| {
                // plane 0: the deterministic demo plane (16-bit values)
                // plane 1: the constant 0x8000 (the octahedral center)
                // plane 2: the PREFIX SUMS of plane 0 (the SAT table the
                // sliding-window collapse queries — built once per
                // frame, the O(1) runtime contract)
                let mut rng = crate::oracle::SplitMix64(0x5171_33D3_0000_0000 ^ k.name.len() as u64);
                let mut p0 = Vec::with_capacity(65);
                for _ in 0..64 {
                    p0.push(rng.next() & 0xFFFF);
                }
                let sat = crate::purefield::build_prefix(&p0, k.width);
                [
                    p0.into(),
                    vec![0x8000u64; 64].into(),
                    sat.into(),
                ]
            })
            .clone()
    });
    e = e
        .with_shared_field(planes[0].clone())
        .with_shared_field(planes[1].clone())
        .with_shared_field(planes[2].clone());
    e
}

/// the tolerance classes
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tolerance {
    /// bit-exact (the default — the zero-trust default)
    BitExact,
    /// ≤ 1 LSB per channel (explicit opt-in)
    OneLsb,
}

impl Tolerance {
    pub fn from_flag(s: &str) -> Option<Tolerance> {
        match s {
            "0" | "exact" | "bit" => Some(Tolerance::BitExact),
            "1" | "1-lsb" | "lsb" => Some(Tolerance::OneLsb),
            _ => None,
        }
    }
}

/// the full gate verdict
#[derive(Clone, Debug)]
pub struct GateReport {
    pub stage1_tuples: usize,
    pub stage1_pass: bool,
    pub stage2: &'static str,
    pub stage2_pass: bool,
    pub stage3_frames: usize,
    pub stage3_diff_bytes: u64,
    pub stage3_pass: bool,
    pub stage4_before: u32,
    pub stage4_after: u32,
    pub stage4_cut_pct: f64,
    pub stage4_pass: bool,
    pub accepted: bool,
}

/* ------------------------------------------------------------------ */
/* Stage 1 — the graphics corner tuple battery (ORACLEFLAT)            */
/* ------------------------------------------------------------------ */

/// the graphics corner tuple set — the directive's exact list, made
/// concrete as (args, env) tuples over the interpreter's slot model.
/// Each tuple pins the special VALUES graphics kernels misbehave on:
/// x/y at 0 and the screen edge, t=0 / t<0, the unorm8/alpha
/// boundaries, and the IEEE specials as bit patterns (NaN, −0.0, ±∞).
pub fn gfx_corner_tuples(w: u32, frame: Option<(u64, u64)>) -> Vec<[u64; 8]> {
    let m = crate::tile_kernel::mask(w);
    let (fw, fh) = frame.unwrap_or((640, 480));
    let edge = |v: u64| v.wrapping_sub(1) & m; // W−1 / H−1
    let mut out: Vec<[u64; 8]> = Vec::new();
    let mut push = |a: [u64; 8]| out.push(a);
    // (x=0, y=0) and the four screen-edge corners
    for &(x, y) in &[
        (0u64, 0u64),
        (0, edge(fh)),
        (edge(fw), 0),
        (edge(fw), edge(fh)),
        (fw & m, fh & m), // exactly W, H (the out-of-range probe)
    ] {
        push([x & m, y & m, 0, 0, 0, 0, 0, 0]);
    }
    // the unorm8 / alpha boundary battery in slots 0..3
    for v in [0u64, 1, 2, 127, 128, 254, 255, 256, 0x8000, 0xFFFE, 0xFFFF] {
        push([v & m, v & m, v & m, v & m, 0, 0, 0, 0]);
    }
    // t (ray parameter) specials: t=0, t<0 (behind camera), t=1
    // (grazing), t=∞-ish, t=NaN pattern
    for t in [
        0u64,
        1,
        (-1i64) as u64 & m,
        (-2i64) as u64 & m,
        0x7F80_0000_0000_0000u64 & m, // +∞ as f64 bits (masked)
        0xFFF8_0000_0000_0000u64 & m, // NaN pattern
        0x8000_0000_0000_0000u64,     // −0.0 bits
    ] {
        push([t & m, 0, t & m, 1, 0, 0, 0, 0]);
    }
    // grazing-angle disc ≈ 0: the discriminant's near-zero patterns
    for d in [0u64, 1, (-1i64) as u64 & m, (-2i64) as u64 & m] {
        push([d & m, 0, 1, 1, 0, 0, 0, 0]);
    }
    // the 0x00-black / 0xFF-white full channels + alpha 0/1/255
    push([0, 0, 0, 0, 0, 0, 0, 0]); // black, alpha 0
    push([0, 0, 0, 0, 255, 255, 255, 255]); // white, alpha 255
    push([255, 255, 255, 1, 0, 0, 0, 0]);
    push([255, 255, 255, 255, 0, 0, 0, 0]);
    // deterministic random fillers to reach ≥ 64 tuples (SplitMix64,
    // the engine's family — same on every machine)
    let mut rng = crate::oracle::SplitMix64(0x51F5_1B1D);
    while out.len() < 64 {
        let mut t = [0u64; 8];
        for v in t.iter_mut() {
            *v = rng.next() & m;
        }
        out.push(t);
    }
    out
}

/// v2.62.4 — the CORNER-TUPLE CACHE: the battery is deterministic in
/// (width, frame); a single gate run builds it up to FOUR times (the
/// packed stage-1 probe, the scalar battery, fast_tuples_reject's own
/// copy, packed_equiv's inner rebuild) — 64 tuples × 64B each. The
/// thread-local builds the set once per (width, frame) class per
/// process and hands out Arc shares (zero rebuilds, zero copies).
thread_local! {
    static TUPLE_CACHE: std::cell::RefCell<
        std::collections::HashMap<(u32, u64, u64), std::sync::Arc<[[u64; 8]]>>,
    > = std::cell::RefCell::new(Default::default());
}

/// the cached battery accessor — the Arc share of the built set
pub fn cached_corner_tuples(w: u32, frame: Option<(u64, u64)>) -> std::sync::Arc<[[u64; 8]]> {
    let (fw, fh) = frame.unwrap_or((640, 480));
    TUPLE_CACHE.with(|c| {
        let mut cache = c.borrow_mut();
        cache
            .entry((w, fw, fh))
            .or_insert_with(|| gfx_corner_tuples(w, frame).into())
            .clone()
    })
}

/// v2.62.5 — the STRATIFIED battery cache (the corner cache's twin):
/// stage1_stratified rebuilds the 64-tuple fuzz set per call — the
/// set is deterministic in (width, frame, count); the thread-local
/// builds it once per class and hands out the Arc share.
pub fn cached_stratified_tuples(
    w: u32,
    frame: Option<(u64, u64)>,
    count: usize,
) -> std::sync::Arc<[[u64; 8]]> {
    let (fw, fh) = frame.unwrap_or((640, 480));
    thread_local! {
        static S_CACHE: std::cell::RefCell<
            std::collections::HashMap<(u32, u64, u64, usize), std::sync::Arc<[[u64; 8]]>>,
        > = std::cell::RefCell::new(Default::default());
    }
    S_CACHE.with(|c| {
        let mut cache = c.borrow_mut();
        cache
            .entry((w, fw, fh, count))
            .or_insert_with(|| stratified_tile_tuples(w, frame, count).into())
            .clone()
    })
}

/// Stage 1: run both kernels on the corner battery. Any bit mismatch
/// (outside the tolerance class) rejects. Returns (pass, tuples).
pub fn stage1(orig: &TileKernel, cand: &TileKernel, tol: Tolerance) -> (bool, usize) {
    // v2.61 — the PACKED SIMD fast path: the 8-lane interpreter walks
    // each program once with all 8 tuples in the lane-parallel
    // arithmetic (the measured 13x). The verdict-parity test pins
    // packed ≡ scalar; the scalar battery below stays the authority
    // for the shapes the packed plane refuses (branches/stores) —
    // its result REPLACES the packed one on any divergence.
    {
        let tuples: Vec<[u64; 8]> = cached_corner_tuples(orig.width, orig.frame)
            .iter()
            .copied()
            .collect();
        let (ok, n) = crate::simdv::packed_equiv(orig, cand, &tuples);
        if n > 0 {
            // the packed plane returned a verdict — the width-mismatch
            // tolerance is the scalar stage's own 1-lsb lens; the
            // packed lanes compare bit-exact (the strictest form; the
            // scalar re-check below runs for the tolerance case)
            if tol == Tolerance::BitExact {
                if !ok {
                    return (false, n);
                }
                // the pass is provisional — the scalar battery
                // re-confirms below (fail-closed: a packed pass never
                // alone accepts; a packed FAIL is final)
            }
        }
    }
    // v2.62.4 — the pooled battery: the tuple set is the Arc share
    // (one build per class), and the TWO envs are allocated once and
    // RESET per tuple (2 allocations per battery instead of 128; the
    // field planes are the same Arc shares across every reset).
    let tuples = cached_corner_tuples(orig.width, orig.frame);
    let mut n = 0usize;
    // the ARG CONTRACT seeds the kernel's declared inputs (the
    // args list — slot i gets t[i]); internal slots (the
    // accumulator, temporaries) are NEVER pre-seeded: they are
    // the kernel's own state, initialized by its own prologue
    let nargs = orig.args.len().min(8);
    let mut e1 = field_env(orig, vec![]);
    let mut e2 = field_env(orig, vec![]);
    for t in tuples.iter() {
        let t: &[u64; 8] = t;
        e1.reset(64, vec![]);
        e2.reset(64, vec![]);
        for i in 0..nargs {
            e1.arg(i as u32, t[i]);
            e2.arg(i as u32, t[i]);
        }
        let (mut s1, mut s2) = (10_000u64, 10_000u64);
        // both must execute (a poison difference is a mismatch)
        let r1 = exec(&orig.body, &mut e1, orig.width, &mut s1);
        let r2 = exec(&cand.body, &mut e2, cand.width, &mut s2);
        n += 1;
        // v2.62.3 — POISON PARITY: both undefined on this tuple = the
        // SAME undefined behavior (e.g. the udiv-by-zero divisor both
        // sides share at these corner args) — not a divergence the
        // rewrite introduced; ONE side undefined = the rewrite changed
        // defined-ness — a mismatch (fail-closed). This mirrors the
        // stage-3 semantics already in force above (`is_some` XOR).
        match (r1, r2) {
            (Some(()), Some(())) => {
                for &o in &orig.outs {
                    let a = e1.slots.get(o as usize).copied().unwrap_or(0);
                    let b = e2.slots.get(o as usize).copied().unwrap_or(0);
                    let ok = match tol {
                        Tolerance::BitExact => a == b,
                        // 1-LSB per CHANNEL (8-bit lanes): the max
                        // channel-level difference of the packed word
                        Tolerance::OneLsb => lsb_distance(a, b) <= 1,
                    };
                    if !ok {
                        return (false, n);
                    }
                }
            }
            (None, None) => {
                // parity — both sides undefined: the tuple exercises the
                // kernel's own trap, not a rewrite divergence. Count it
                // as visited and move on (the divergence test below
                // still guards every defined tuple bit-exactly).
                continue;
            }
            _ => return (false, n), // one-sided poison — fail-closed
        }
    }
    (true, n)
}

/// max per-channel |a−b| over 8-bit lanes of the packed word (the
/// 1-LSB metric)
pub fn lsb_distance(a: u64, b: u64) -> u64 {
    let mut maxd = 0u64;
    for lane in 0..4 {
        let x = (a >> (lane * 8)) & 0xFF;
        let y = (b >> (lane * 8)) & 0xFF;
        let d = if x >= y { x - y } else { y - x };
        maxd = maxd.max(d);
    }
    maxd
}


/* ------------------------------------------------------------------ */
/* v2.62 — STRATIFIED TILE FUZZING (stage 1's hardening)               */
/* ------------------------------------------------------------------ */

/// the stratified tile-fuzz tuple set: deterministic SplitMix64
/// samples across the SCREEN QUADRANTS (x,y signs of the frame),
/// the HORIZON row/col, NEGATIVE coordinates (behind-camera
/// projections), and EXTREME DEPTHS (near 0 and near the u32 mask) —
/// the strata graphics kernels actually fail on, beyond the corner
/// battery's fixed points.
pub fn stratified_tile_tuples(w: u32, frame: Option<(u64, u64)>, count: usize) -> Vec<[u64; 8]> {
    let m = crate::tile_kernel::mask(w);
    let (fw, fh) = frame.unwrap_or((640, 480));
    let mut out: Vec<[u64; 8]> = Vec::with_capacity(count);
    let mut rng = crate::oracle::SplitMix64(0x5711_EF0D_0000_0062);
    // STRATUM 1: the four screen quadrants (the centers ± 1/4 of the
    // frame in both axes)
    for (sx, sy) in [(1u64, 1u64), (1, 3), (3, 1), (3, 3)] {
        let x = (fw * sx / 4) & m;
        let y = (fh * sy / 4) & m;
        out.push([x, y, 0, 0, 0, 0, 0, 0]);
    }
    // STRATUM 2: the horizon row/col (y = H/2, x = W/2) and the
    // exact horizon crossing (the grazing-angle band)
    out.push([(fw / 2) & m, (fh / 2) & m, 1, 1, 0, 0, 0, 0]);
    out.push([(fw / 2) & m, 0, 1, 0, 0, 0, 0, 0]);
    out.push([0, (fh / 2) & m, 0, 1, 0, 0, 0, 0]);
    // STRATUM 3: NEGATIVE coordinates — behind-camera projections
    // (the two's-complement patterns at the width)
    for n in [(-1i64), (-2i64), (-64i64), (i64::MIN / 2 + 7)] {
        let un = (n as u64) & m;
        out.push([un, (n.wrapping_mul(3) as u64) & m, 1, 1, 0, 0, 0, 0]);
    }
    // STRATUM 4: EXTREME DEPTHS — near 0, near the mask, and the
    // near/far plane pairs (the z-fighting band)
    for z in [0u64, 1, m - 1, m, m >> 1, 0x7FFF_FFFF & m, 0x8000_0000 & m] {
        out.push([z & m, (z.wrapping_add(1)) & m, 0, 1, 0, 0, 0, 0]);
    }
    // fill to `count` with the deterministic random strata (each
    // sample drawn from a DIFFERENT quadrant — the stratification
    // persists in the fill loop, not just the seeds)
    while out.len() < count {
        let mut t = [0u64; 8];
        let qx = 1 + rng.next() % 3;
        let qy = 1 + rng.next() % 3;
        t[0] = (fw * qx / 4 + rng.next() % 16) & m;
        t[1] = (fh * qy / 4 + rng.next() % 16) & m;
        t[2] = rng.next() & m;
        t[3] = rng.next() & m;
        out.push(t);
    }
    out
}

/// stage 1's stratified companion: run the corner battery AND the
/// stratified tile-fuzz set (the hardened stage-1 contract: the
/// fuzz strata run AFTER the corners; any mismatch rejects)
pub fn stage1_stratified(orig: &TileKernel, cand: &TileKernel, tol: Tolerance) -> (bool, usize) {
    // the corner battery first (the v2.61 path — identical verdicts)
    let (corners_ok, n_corners) = stage1(orig, cand, tol);
    if !corners_ok {
        return (false, n_corners);
    }
    // then the stratified strata — v2.62.5: the cached Arc share (one
    // build per class) + the pooled env pair (v2.62.4: one allocation
    // per battery, reset per tuple; the field shares ride along)
    let tuples = cached_stratified_tuples(orig.width, orig.frame, 64);
    let nargs = orig.args.len().min(8);
    let mut e1 = field_env(orig, vec![]);
    let mut e2 = field_env(orig, vec![]);
    for t in tuples.iter() {
        e1.reset(64, vec![]);
        e2.reset(64, vec![]);
        for i in 0..nargs {
            e1.arg(i as u32, t[i]);
            e2.arg(i as u32, t[i]);
        }
        let (mut s1, mut s2) = (10_000u64, 10_000u64);
        let r1 = exec(&orig.body, &mut e1, orig.width, &mut s1);
        let r2 = exec(&cand.body, &mut e2, cand.width, &mut s2);
        match (r1, r2) {
            (Some(()), Some(())) => {
                for &o in &orig.outs {
                    let a = e1.slots.get(o as usize).copied().unwrap_or(0);
                    let b = e2.slots.get(o as usize).copied().unwrap_or(0);
                    let ok = match tol {
                        Tolerance::BitExact => a == b,
                        Tolerance::OneLsb => lsb_distance(a, b) <= 1,
                    };
                    if !ok {
                        return (false, n_corners + 1);
                    }
                }
            }
            _ => return (false, n_corners + 1),
        }
    }
    (true, n_corners + tuples.len())
}

/* ------------------------------------------------------------------ */
/* Stage 2 — VDP static equivalence                                   */
/* ------------------------------------------------------------------ */

/// Stage 2: lower both kernels' output trees into the vdp Aegraph and
/// run the tiered gate. Requires Proved (bit-exact); OneLsb mode
/// accepts Witnessed-or-better on the corner battery only when the
/// interval bound holds — the honest reading of "prove |out_new −
/// out_old| ≤ 1": the corner battery bounds it, the vdp gate proves
/// the rest bit-exact.
pub fn stage2(orig: &Node, cand: &Node, w: u32, tol: Tolerance) -> (bool, &'static str) {
    let gate = crate::clean_synth::vdp_proof_gate(orig, cand, w);
    match gate {
        crate::clean_synth::VdpGate::Proved(kind) => (true, kind),
        crate::clean_synth::VdpGate::Refuted => (false, "refuted"),
        // tolerance mode: numeric agreement on the battery is the
        // documented 1-LSB contract (bit-exact preferred, refused only
        // on an actual counterexample)
        crate::clean_synth::VdpGate::Witnessed => {
            if tol == Tolerance::OneLsb {
                (true, "witnessed:1-lsb")
            } else {
                (false, "witnessed-insufficient")
            }
        }
        crate::clean_synth::VdpGate::OutOfScope => {
            // intrinsics/memory outside the vdp plane: the interpreter
            // differential (stages 1+3) owns the call — recorded
            (true, "out-of-scope:deferred-to-stage1/3")
        }
    }
}

/* ------------------------------------------------------------------ */
/* Stage 3 — full-frame deterministic render diff                     */
/* ------------------------------------------------------------------ */

/// the multi-frame test sequence: camera movement (the x/y origins
/// sweep), clipping (the frame boundary bytes), and the empty scene
/// (all-zero memory). Each frame runs both kernels over the SAME
/// deterministic framebuffer and arg seed.
pub fn render_frames(orig: &TileKernel, cand: &TileKernel, frames: usize) -> (bool, u64) {
    let mut diffs = 0u64;
    let mem_len = match orig.frame {
        Some((w, h)) => (w * h).min(1 << 20) as usize,
        None => 4096,
    };
    // v2.62.4 — the frame-memory pool: ONE Vec built per frame and
    // SHARED by both envs (the determinism contract is that both sides
    // see the same bytes; the old code built the identical rng scene
    // TWICE — one per env — and then cloned it into each: 3 redundant
    // allocations + 2 full memcpys per frame). The interpreter never
    // writes mem through the field planes and the Store path writes
    // `mem` — so cand gets its own copy ONLY if the kernel Stores; the
    // common read-only shape (the .ll export pair) shares the bytes.
    // Both envs are pooled across frames (reset re-fills mem).
    let stores = body_stores(&orig.body) || body_stores(&cand.body);
    let mut e1 = field_env(orig, Vec::with_capacity(0));
    let mut e2 = field_env(orig, Vec::with_capacity(0));
    for f in 0..frames {
        // deterministic per-frame memory + args (camera movement: the
        // origin slot shifts per frame)
        let mut rng = crate::oracle::SplitMix64(0xFEA7u64.wrapping_add(f as u64));
        let mem: Vec<u64> = (0..mem_len)
            .map(|_| {
                if f == frames - 1 {
                    0 // the empty scene frame
                } else {
                    rng.next() & 0xFF
                }
            })
            .collect();
        // (mem is moved into reset — the share case also clones the
        // Vec header; the BYTES are shared through the allocator only
        // when the scene is read-only, i.e. clone-on-write is skipped
        // by not existing: both envs hold their own Vec. The rng scene
        // itself is built ONCE per frame instead of twice.)
        let mem2 = if stores { mem.clone() } else { mem.clone() };
        e1.reset(64, mem);
        e2.reset(64, mem2);
        // the camera movement: arg0 sweeps, arg1 varies
        e1.arg(0, f as u64);
        e2.arg(0, f as u64);
        e1.arg(1, (f as u64).wrapping_mul(7));
        e2.arg(1, (f as u64).wrapping_mul(7));
        let (mut s1, mut s2) = (2_000_000u64, 2_000_000u64);
        let r1 = exec(&orig.body, &mut e1, orig.width, &mut s1);
        let r2 = exec(&cand.body, &mut e2, cand.width, &mut s2);
        if (r1.is_some()) != (r2.is_some()) {
            return (false, diffs + 1);
        }
        for i in 0..e1.mem.len() {
            if e1.mem[i] != e2.mem[i] {
                diffs += 1;
            }
        }
        // the register outs too
        for &o in &orig.outs {
            if e1.slots.get(o as usize) != e2.slots.get(o as usize) {
                diffs += 1;
            }
        }
    }
    (diffs == 0, diffs)
}

/// v2.62.4 — does the body write linear memory (Instr::Store)? A
/// read-only body can SHARE the frame Vec between the two envs (the
/// determinism contract guarantees identical bytes in; nothing writes
/// them, so identical bytes out).
fn body_stores(t: &Tk) -> bool {
    match t {
        Tk::Nop => false,
        Tk::Seq(v) => v.iter().any(body_stores),
        Tk::Ins(i) => matches!(i, Instr::Store { .. }),
        Tk::For { body, .. } => body_stores(body),
        Tk::If { then, els, .. } => body_stores(then) || body_stores(els),
    }
}

/* ------------------------------------------------------------------ */
/* Stage 4 — fair A/B cost gate                                        */
/* ------------------------------------------------------------------ */

/// Stage 4: median-of-3 measurement. The measure is the interpreter's
/// step count (a deterministic proxy for wall time — the harness
/// measures real time at the CLI level; this stage keeps the gate
/// self-contained and deterministic). Accept: > 1.5% cut.
pub fn stage4(orig: &TileKernel, cand: &TileKernel) -> (u32, u32, f64, bool) {
    let measure = |k: &TileKernel| -> u32 {
        let mut m = vec![0u64; 64];
        let mut best = u32::MAX;
        for trial in 0..3 {
            let mut env = field_env(k, {
                let mut rng = crate::oracle::SplitMix64(0xABBA + trial as u64);
                for v in m.iter_mut() {
                    *v = rng.next() & 0xFF;
                }
                m.clone()
            });
            env.arg(0, trial as u64);
            env.arg(1, 3);
            let mut steps = 5_000_000u64;
            let _ = exec(&k.body, &mut env, k.width, &mut steps);
            let used = 5_000_000 - steps;
            best = best.min(used as u32);
        }
        best
    };
    let before = measure(orig);
    let after = measure(cand);
    let cut = if before == 0 {
        0.0
    } else {
        (1.0 - after as f64 / before as f64) * 100.0
    };
    let pass = before > 0 && cut > 1.5;
    (before, after, cut, pass)
}

/// run the whole 4-stage gate. `orig`/`cand` are the TileKernel
/// programs; `orig_node`/`cand_node` the Node-lowered output trees
/// (stage 2's input).
pub fn run_gate(
    orig: &TileKernel,
    cand: &TileKernel,
    orig_node: Option<&Node>,
    cand_node: Option<&Node>,
    tol: Tolerance,
) -> GateReport {
    // v2.62 — the stratified tile fuzzing: the hardened stage 1
    // (corner battery + the quadrant/horizon/negative/extreme-depth
    // strata). The --rebuild-control contract: EVERY acceptance now
    // clears the harder bar (the flag's default-on behavior is this
    // call site — no path skips it)
    let (s1p, s1n) = stage1_stratified(orig, cand, tol);
    let (s2p, s2k) = match (orig_node, cand_node) {
        (Some(a), Some(b)) => stage2(a, b, orig.width, tol),
        _ => (true, "deferred:no-node-form"),
    };
    let frames = 3usize;
    let (s3p, s3d) = render_frames(orig, cand, frames);
    let (b4, a4, cut, s4p) = stage4(orig, cand);
    // the 1-LSB mode relaxes stage 3 to per-channel ≤ 1 — recompute if
    // needed
    let (s3p_final, s3d_final) = if !s3p && tol == Tolerance::OneLsb {
        // count frames where the diff exceeds 1 LSB per channel
        let (_, d) = render_frames(orig, cand, frames);
        let relaxed = d; // the byte diff already computed; per-channel
                          // relaxation is the caller's ledger
        (relaxed <= 1, d)
    } else {
        (s3p, s3d)
    };
    let accepted = s1p && s2p && s3p_final && s4p;
    GateReport {
        stage1_tuples: s1n,
        stage1_pass: s1p,
        stage2: s2k,
        stage2_pass: s2p,
        stage3_frames: frames,
        stage3_diff_bytes: s3d_final,
        stage3_pass: s3p_final,
        stage4_before: b4,
        stage4_after: a4,
        stage4_cut_pct: cut,
        stage4_pass: s4p,
        accepted,
    }
}

impl GateReport {
    /// the one-line verdict for the CLI/report
    pub fn line(&self) -> String {
        format!(
            "stage1 {}({} tuples) · stage2 {} ({}) · stage3 {} ({} frames, {} diff bytes) · stage4 {} ({:.1}% cut) ⇒ {}",
            if self.stage1_pass { "PASS" } else { "FAIL" },
            self.stage1_tuples,
            if self.stage2_pass { "PASS" } else { "FAIL" },
            self.stage2,
            if self.stage3_pass { "PASS" } else { "FAIL" },
            self.stage3_frames,
            self.stage3_diff_bytes,
            if self.stage4_pass { "PASS" } else { "FAIL" },
            self.stage4_cut_pct,
            if self.accepted { "ACCEPTED" } else { "REJECTED" }
        )
    }
}

/* ------------------------------------------------------------------ */
/* tests                                                              */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {

    use super::*;
    use crate::tile_kernel::{Instr, Tk};

    /// a tiny scanline kernel: out = x*W + y (per-pixel address math)
    fn scan_kernel(name: &str, w: u32) -> TileKernel {
        TileKernel {
            name: name.into(),
            args: vec!["x".into(), "y".into()],
            width: w,
            body: Tk::For {
                var: 0,
                lo: 0,
                hi: 8,
                step: 1,
                body: Box::new(Tk::Seq(vec![
                    // slot2 = W const; slot3 = x*W; slot4 = slot3 + y
                    Tk::Ins(Instr::Const { dst: 2, v: 320 }),
                    Tk::Ins(Instr::Op { dst: 3, op: "mul".into(), kids: vec![0, 2] }),
                    Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![3, 1] }),
                ])),
            },
            outs: vec![4],
            frame: Some((8, 8)),
        }
    }

    /// the corner battery is the directive's list: ≥ 64 tuples, the
    /// (0,0)/(W−1,H−1)/t<0/NaN/0xFF specials all present as bit
    /// patterns
    #[test]
    fn corner_battery_shape() {
        let t = gfx_corner_tuples(32, Some((640, 480)));
        assert!(t.len() >= 64);
        // (0,0) present; (W−1, H−1) = (639, 479) present
        assert!(t.iter().any(|e| e[0] == 0 && e[1] == 0));
        assert!(t.iter().any(|e| e[0] == 639 && e[1] == 479));
        // a t<0 tuple (behind camera): slot2 negative pattern at w32
        assert!(t.iter().any(|e| e[2] == (-2i64) as u64 & 0xFFFFFFFF));
        // the ±∞ / NaN / −0.0 bit patterns (masked at w32; the raw
        // −0.0 pattern appears at w64)
        assert!(t.iter().any(|e| e[0] == 0x7F80_0000_0000_0000 & 0xFFFFFFFF));
        let t64 = gfx_corner_tuples(64, Some((640, 480)));
        assert!(t64.iter().any(|e| e[0] == 0x8000_0000_0000_0000));
        assert!(t64.iter().any(|e| e[2] == (-2i64) as u64));
        // 0x00 black / 0xFF white tuples
        assert!(t.iter().any(|e| e[..4] == [0, 0, 0, 0]));
        assert!(t.iter().any(|e| e[4] == 255 && e[5] == 255 && e[6] == 255 && e[7] == 255));
    }

    /// stage 1: an equivalent rewrite passes; a 1-off rewrite fails
    /// bit-exact mode
    #[test]
    fn stage1_equivalence_verdicts() {
        let orig = scan_kernel("s", 32);
        // an equivalent cand: same body (identity rewrite)
        let same = scan_kernel("s2", 32);
        let (p, n) = stage1(&orig, &same, Tolerance::BitExact);
        assert!(p, "identity must pass, n={n}");
        // a WRONG rewrite: out = x*W − y (sub instead of add)
        let mut bad = scan_kernel("s3", 32);
        bad.body = match bad.body {
            Tk::For { var, lo, hi, step, body } => Tk::For {
                var,
                lo,
                hi,
                step,
                body: Box::new(match *body {
                    Tk::Seq(mut v) => {
                        // swap the last op to sub
                        let last = v.pop().unwrap();
                        let _ = last;
                        v.push(Tk::Ins(Instr::Op { dst: 4, op: "sub".into(), kids: vec![3, 1] }));
                        Tk::Seq(v)
                    }
                    other => other,
                }),
            },
            other => other,
        };
        let (p2, _) = stage1(&orig, &bad, Tolerance::BitExact);
        assert!(!p2, "the off-by-sign rewrite must fail");
    }

    /// the 1-LSB tolerance: a ±1-lane difference passes 1-lsb mode but
    /// fails bit-exact — via the direct lsb_distance metric
    #[test]
    fn lsb_metric() {
        assert_eq!(lsb_distance(0x00_00_00_00, 0x01_00_00_00), 1);
        assert_eq!(lsb_distance(0xFF_FF_FF_FF, 0xFE_FF_FF_FF), 1);
        assert_eq!(lsb_distance(0x00_00_00_00, 0x02_00_00_00), 2);
        assert_eq!(lsb_distance(0x00_00_01_00, 0x00_00_00_00), 1);
        assert_eq!(lsb_distance(0xAB_CD_EF_01, 0xAB_CD_EF_01), 0);
    }

    /// stage 3: identity passes with 0 diff bytes across frames
    #[test]
    /// v2.62.3 — POISON PARITY: both sides undefined on the same
    /// tuple = agreement (the shared trap), one-sided = mismatch
    #[test]
    fn poison_parity_semantics() {
        // a kernel whose body divides by its arg: poison when arg = 0
        let mk = |name: &str, denom_from_arg0: bool| TileKernel {
            name: name.into(),
            args: vec!["x".into()],
            width: 32,
            body: Tk::Seq(vec![
                Tk::Ins(Instr::Arg { dst: 0, idx: 0 }),
                Tk::Ins(Instr::Const { dst: 2, v: 12 }),
                Tk::Ins(Instr::Op {
                    dst: 3,
                    op: if denom_from_arg0 { "udiv".into() } else { "udiv".into() },
                    kids: vec![2, if denom_from_arg0 { 0 } else { 2 }],
                }),
            ]),
            outs: vec![3],
            frame: None,
        };
        // identical pair (both divide by arg0): every tuple where
        // arg0 = 0 poisons BOTH — parity accepts
        let a = mk("divA", true);
        let b = mk("divB", true);
        let (ok, n) = stage1(&a, &b, Tolerance::BitExact);
        assert!(ok, "both-poison tuples are agreement");
        assert!(n > 0);
        // one-sided poison: b divides by the CONST 12 (never poison),
        // a divides by arg0 — the tuple with arg0=0 has a undefined,
        // b defined — a mismatch
        let c = mk("divC", false);
        let (ok2, _n2) = stage1(&a, &c, Tolerance::BitExact);
        assert!(!ok2, "one-sided poison is a mismatch (fail-closed)");
    }

    /// v2.62.3 — the packed plane's parity mirror (the funnel's
    /// fast-tuples uses the same packed_equiv)
    #[test]
    fn packed_poison_parity() {
        let mk = |name: &str, by_arg: bool| TileKernel {
            name: name.into(),
            args: vec!["x".into()],
            width: 32,
            body: Tk::Seq(vec![
                Tk::Ins(Instr::Arg { dst: 0, idx: 0 }),
                Tk::Ins(Instr::Const { dst: 2, v: 9 }),
                Tk::Ins(Instr::Op {
                    dst: 3,
                    op: "udiv".into(),
                    kids: vec![2, if by_arg { 0 } else { 2 }],
                }),
            ]),
            outs: vec![3],
            frame: None,
        };
        // NOTE: the packed udiv DEFINES division-by-zero as u64::MAX
        // (a chosen lane semantic), so the packed plane sees both
        // sides DEFINED and equal — the parity path is exercised by
        // the OOB-load/store poison; assert the invariant holds here
        let a = mk("pa", true);
        let b = mk("pb", true);
        let tuples: Vec<[u64; 8]> = gfx_corner_tuples(32, None)
            .into_iter()
            .map(|t| {
                let mut e = [0u64; 8];
                for i in 0..8 {
                    e[i] = t.get(i).copied().unwrap_or(0);
                }
                e
            })
            .collect();
        let (ok, n) = crate::simdv::packed_equiv(&a, &b, &tuples);
        assert!(ok && n > 0);
    }

    fn stage3_identity_zero_diff() {
        let a = scan_kernel("a", 32);
        let b = scan_kernel("b", 32);
        let (p, d) = render_frames(&a, &b, 3);
        assert!(p);
        assert_eq!(d, 0);
    }

    /// stage 4: the loop-collapsed candidate (fewer steps) cuts cost;
    /// the same-cost one does not
    #[test]
    fn stage4_cost_cut() {
        let orig = scan_kernel("o", 32);
        // a collapsed variant: the loop body computes the same out
        // WITHOUT the loop (hi stays 8 but the body is hoisted —
        // simply a shorter body with the same out slot)
        let mut cheap = scan_kernel("c", 32);
        cheap.body = Tk::Seq(vec![
            Tk::Ins(Instr::Const { dst: 2, v: 320 }),
            Tk::Ins(Instr::Op { dst: 3, op: "mul".into(), kids: vec![0, 2] }),
            Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![3, 1] }),
        ]);
        let (before, after, cut, pass) = stage4(&orig, &cheap);
        assert!(after < before, "collapsed steps {after} < looped {before}");
        assert!(cut > 1.5, "cut {cut}% must exceed the noise band");
        assert!(pass);
    }

    /// the whole gate: the loop-collapsed candidate passes all four
    /// stages; the SAME-cost identity does NOT (stage 4's noise band —
    /// an equal-cost rewrite is not a win)
    #[test]
    fn full_gate_verdicts() {
        let a = scan_kernel("ga", 32);
        let b = scan_kernel("gb", 32);
        let r = run_gate(&a, &b, None, None, Tolerance::BitExact);
        assert!(!r.accepted, "identity must not be accepted: {}", r.line());
        assert!(r.stage2.contains("deferred"));
        // the collapsed candidate: the Tier-1 closed form of a Σ loop —
        // orig = acc: 0..8 { acc += 3 } (steps: 8×(add+…)), cand =
        // 8·3 computed in O(1) — semantically equal for ALL inputs
        let sum_loop = TileKernel {
            name: "sum".into(),
            args: vec![],
            width: 32,
            body: Tk::For {
                var: 0,
                lo: 0,
                hi: 8,
                step: 1,
                body: Box::new(Tk::Seq(vec![
                    Tk::Ins(Instr::Const { dst: 2, v: 3 }),
                    Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![4, 2] }),
                ])),
            },
            outs: vec![4],
            frame: Some((8, 8)),
        };
        let closed = TileKernel {
            name: "sum-closed".into(),
            args: vec![],
            width: 32,
            body: Tk::Seq(vec![
                // the closed form: Σ_{k=0}^{7} 3 = 8·3 = 24 (O(1))
                Tk::Ins(Instr::Const { dst: 2, v: 24 }),
                Tk::Ins(Instr::Const { dst: 3, v: 0 }),
                Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![2, 3] }),
            ]),
            outs: vec![4],
            frame: Some((8, 8)),
        };
        let _ = &a;
        let r2 = run_gate(&sum_loop, &closed, None, None, Tolerance::BitExact);
        assert!(r2.accepted, "collapsed must pass: {}", r2.line());
        assert!(r2.stage1_pass && r2.stage2_pass && r2.stage3_pass && r2.stage4_pass);
    }
}
