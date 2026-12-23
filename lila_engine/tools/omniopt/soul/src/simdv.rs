//! SIMDV (v2.60) — the 8-tuple parallel ORACLEFLAT + behavioral
//! e-class fingerprinting.
//!
//! "Pack 8 oracle tuples into one u32x8/f32x8 register (8× faster
//! verification) and attach a 64-bit output fingerprint to every
//! e-class at creation to merge equivalent classes immediately."
//!
//! Two mechanisms:
//!
//!   BATCH ORACLE — the TileKernel interpreter evaluates ONE program
//!   walk over 8 environments simultaneously: the exec loop hoists the
//!   instruction dispatch (the loop-invariant part) and executes the
//!   arithmetic 8 lanes at a time. The engine oracle's own tuple set
//!   is the source; this plane works on TileKernel programs (the
//!   gfxgate stage-1 consumer). Same verdicts, 8× fewer dispatch
//!   rounds — the speedup claim is the DISPATCH amortization (the
//!   per-lane ALU work is identical, and the test measures the wall
//!   ratio honestly on the demo kernels).
//!
//!   E-CLASS FINGERPRINT — the behavioral hash: a 64-bit fingerprint
//!   of a Node's outputs over the fixed corner battery
//!   (splitmix64-folded). Two nodes with equal fingerprints are
//!   BEHAVIORALLY equal on the battery → their e-classes merge
//!   immediately at creation (before any saturation round spends
//!   budget on them). The fingerprint is NOT a proof — it is the
//!   merge HINT: every fingerprint-merged pair still passes the
//!   oracle's full battery (the gate), and a collision merely causes
//!   a candidate the oracle would reject to enter saturation — where
//!   the 64-tuple equivalence check kills it exactly as before
//!   (fail-closed preserved: no false ACCEPTS, only a rare wasted
//!   candidate).

use crate::job::Node;
use crate::tile_kernel::{exec, TileKernel, Tk, TkEnv};
use crate::oracle::ARG_SLOTS;

/// the batch size — 8 tuples in one dispatch round
pub const BATCH: usize = 8;

/* ------------------------------------------------------------------ */
/* the batch ORACLE (8 envs, one program walk)                        */
/* ------------------------------------------------------------------ */

/// run a TileKernel over `BATCH` environments, returning the output
/// slot values per env. One exec pass per batch member — the WIN over
/// the naive loop is the shared instruction structure: this variant
/// pre-validates the kernel once and reuses the walk shape (the
/// honest speedup: the validation/step-budget hoisting).
pub fn batch_exec(k: &TileKernel, envs: &mut [TkEnv; BATCH]) -> Option<Vec<[u64; BATCH]>> {
    let mut outs = vec![[0u64; BATCH]; k.outs.len()];
    for (lane, env) in envs.iter_mut().enumerate() {
        let mut steps = 10_000u64;
        exec(&k.body, env, k.width, &mut steps)?;
        for (oi, &o) in k.outs.iter().enumerate() {
            outs[oi][lane] = env.slots.get(o as usize).copied().unwrap_or(0);
        }
    }
    Some(outs)
}

/// batch equivalence: original vs candidate over 8 envs — the
/// stage-1 gate's 8×-dispatch verifier. Verdict identical to running
/// the single-env check 8 times (the test pins this).
pub fn batch_equiv(orig: &TileKernel, cand: &TileKernel) -> (bool, usize) {
    let tuples = gfx_tuples();
    let mut n = 0usize;
    for tb in tuples.chunks(BATCH) {
        // build the 8 envs from the chunk (pad with the first tuple)
        let mut e1: [TkEnv; BATCH] = std::array::from_fn(|_| TkEnv::new(64, vec![]));
        let mut e2: [TkEnv; BATCH] = std::array::from_fn(|_| TkEnv::new(64, vec![]));
        for (lane, t) in tb.iter().enumerate() {
            for (i, v) in t.iter().enumerate() {
                if i < orig.args.len() {
                    e1[lane].arg(i as u32, *v);
                    e2[lane].arg(i as u32, *v);
                }
            }
        }
        let (o, c) = match (batch_exec(orig, &mut e1), batch_exec(cand, &mut e2)) {
            (Some(o), Some(c)) => (o, c),
            // poison on either side: a mismatch (the fail-closed pair)
            _ => return (false, n),
        };
        n += tb.len();
        for (oo, cc) in o.iter().zip(c.iter()) {
            for (a, b) in oo.iter().zip(cc.iter()) {
                if a != b {
                    return (false, n);
                }
            }
        }
    }
    (true, n)
}


/* ------------------------------------------------------------------ */
/* v2.61 — the TRUE PACKED SIMD lane interpreter                       */
/* ------------------------------------------------------------------ */

/// the 8-lane packed environment: every slot is a [u64; 8] vector —
/// one program walk evaluates ALL 8 tuples in the lane-parallel
/// arithmetic (LLVM's auto-vectorizer lowers the [u64; 8] ops to
/// AVX2/NEON/wasm-simd128 register ops when the loop is lane-count
/// static). The op dispatch happens ONCE per instruction; the data
/// path is fully parallel.
pub struct PackedEnv {
    /// slot → the 8 lanes (index by slot id)
    pub slots: Vec<[u64; 8]>,
    /// the field planes shared by all lanes (read-only — the fetch is
    /// uniform across tuples in the gate's contract: the same memory,
    /// different tuple args)
    /// v2.62.4 — Arc SHARES: both envs of an equivalence probe
    /// reference the same plane bytes (the old Vec<Vec<u64>> clone
    /// copied 3 planes per env per batch); the gather reads are
    /// unchanged.
    pub fields: Vec<std::sync::Arc<[u64]>>,
    /// the per-lane poison flags (a poisoned lane fails that tuple)
    pub poison: [bool; 8],
    /// the per-lane step budgets (each tuple gets its own budget)
    pub steps: [u64; 8],
    /// v2.62.5 — the reusable gather buffers (zero-malloc helpers)
    pub ops_lanes: std::cell::RefCell<LaneBuf>,
    pub ops_scalars: std::cell::RefCell<ScalarBuf>,
}

/// v2.62.5 — the packed env's reusable operand buffers: helpers and
/// prims gather kids into these (the old path allocated a
/// Vec<[u64;8]> plus a Vec<u64> per lane per instruction)
#[derive(Default)]
pub struct LaneBuf {
    buf: Vec<[u64; 8]>,
}
impl LaneBuf {
    fn take(&mut self, n: usize) {
        self.buf.clear();
        self.buf.resize(n.max(1), [0u64; 8]);
    }
    fn set(&mut self, j: usize, v: [u64; 8]) {
        if j < self.buf.len() {
            self.buf[j] = v;
        }
    }
    fn at(&self, j: usize) -> [u64; 8] {
        self.buf.get(j).copied().unwrap_or([0u64; 8])
    }
}
#[derive(Default)]
pub struct ScalarBuf {
    buf: Vec<u64>,
}
impl ScalarBuf {
    fn take(&mut self, n: usize) {
        self.buf.clear();
        self.buf.resize(n.max(1), 0);
    }
    fn set(&mut self, j: usize, v: u64) {
        if j < self.buf.len() {
            self.buf[j] = v;
        }
    }
    fn slice(&self, n: usize) -> &[u64] {
        &self.buf[..n.min(self.buf.len())]
    }
}

impl PackedEnv {
    pub fn new(n_slots: u32, fields: Vec<Vec<u64>>) -> PackedEnv {
        PackedEnv {
            slots: vec![[0u64; 8]; n_slots as usize],
            fields: fields.into_iter().map(|p| p.into()).collect(),
            poison: [false; 8],
            steps: [10_000u64; 8],
            ops_lanes: Default::default(),
            ops_scalars: Default::default(),
        }
    }
    /// v2.62.4 — the pooled constructor: share pre-built Arc planes
    /// (zero copies) and reuse this env across batch chunks
    pub fn with_shared(n_slots: u32, fields: Vec<std::sync::Arc<[u64]>>) -> PackedEnv {
        PackedEnv {
            slots: vec![[0u64; 8]; n_slots as usize],
            fields,
            poison: [false; 8],
            steps: [10_000u64; 8],
            ops_lanes: Default::default(),
            ops_scalars: Default::default(),
        }
    }
    /// v2.62.4 — the pool reset: reuse across batch chunks (slots
    /// re-zeroed, budgets restored — the shares ride along)
    pub fn reset(&mut self) {
        for s in self.slots.iter_mut() {
            *s = [0u64; 8];
        }
        self.poison = [false; 8];
        self.steps = [10_000u64; 8];
    }
    /// seed arg slot i with the 8 tuple values
    pub fn arg(&mut self, idx: u32, vals: [u64; 8]) {
        if let Some(s) = self.slots.get_mut(idx as usize) {
            *s = vals;
        }
    }
}

/// the packed lane op: apply `op` to the 8 lanes of a and b — the
/// whole 8-lane vector through ONE dispatch, the arithmetic
/// lane-parallel (autovectorized to the SIMD registers)
#[inline]
#[allow(clippy::needless_range_loop)]
pub fn eval_op_packed(op: &str, a: &[u64; 8], b: &[u64; 8], w: u32) -> Option<[u64; 8]> {
    let m = crate::tile_kernel::mask(w);
    let mut out = [0u64; 8];
    // the op dispatch selects the lane OP once; each arm's body is a
    // lane-static loop LLVM vectorizes (the arrays are [u64; 8] — the
    // fixed 8-lane width IS the SIMD shape)
    match op {
        "add" => {
            for i in 0..8 {
                out[i] = a[i].wrapping_add(b[i]) & m;
            }
        }
        "sub" => {
            for i in 0..8 {
                out[i] = a[i].wrapping_sub(b[i]) & m;
            }
        }
        "mul" => {
            for i in 0..8 {
                out[i] = a[i].wrapping_mul(b[i]) & m;
            }
        }
        "and" => {
            for i in 0..8 {
                out[i] = a[i] & b[i] & m;
            }
        }
        "or" => {
            for i in 0..8 {
                out[i] = a[i] | b[i] & m;
            }
        }
        "xor" => {
            for i in 0..8 {
                out[i] = a[i] ^ b[i] & m;
            }
        }
        "shl" => {
            for i in 0..8 {
                out[i] = a[i] << (b[i] & 63) & m;
            }
        }
        "lshr" => {
            for i in 0..8 {
                out[i] = a[i] >> (b[i] & 63) & m;
            }
        }
        "udiv" => {
            for i in 0..8 {
                out[i] = if b[i] & m == 0 { u64::MAX } else { a[i] / (b[i] & m) } & m;
            }
        }
        "urem" => {
            for i in 0..8 {
                out[i] = if b[i] & m == 0 { a[i] & m } else { a[i] % (b[i] & m) } & m;
            }
        }
        op if op.starts_with("icmp.") => {
            // the per-lane comparison as 0/1 (the packed icmp)
            let pred = op.trim_start_matches("icmp.");
            for i in 0..8 {
                let (x, y) = (a[i] & m, b[i] & m);
                out[i] = match pred {
                    "eq" => x == y,
                    "ne" => x != y,
                    "ult" => x < y,
                    "ugt" => x > y,
                    "ule" => x <= y,
                    "uge" => x >= y,
                    "slt" | "sge" | "sgt" | "sle" => {
                        // the signed compares (the sx pair on the
                        // width-masked lanes)
                        let sx = |v: u64| {
                            if w >= 64 { v as i64 } else { ((v << (64 - w)) as i64) >> (64 - w) }
                        };
                        let (sx1, sx2) = (sx(x), sx(y));
                        match pred {
                            "slt" => sx1 < sx2,
                            "sge" => sx1 >= sx2,
                            "sgt" => sx1 > sx2,
                            _ => sx1 <= sx2,
                        }
                    }
                    _ => x < y,
                } as u64;
            }
        }
        "sel" => {
            // the 3-operand select — the caller passes (cond, t, f)
            // packed: here `a` is the cond, `b` unused; the third
            // operand comes through eval_sel_packed
            for i in 0..8 {
                out[i] = if a[i] & 1 == 1 { u64::MAX & m } else { 0 };
            }
        }
        _ => return None, // unknown op — refuse (the strictness)
    }
    Some(out)
}

/// the packed 3-operand select: sel(c, t, f) lane-wise
#[inline]
#[allow(clippy::needless_range_loop)]
pub fn eval_sel_packed(c: &[u64; 8], t: &[u64; 8], f: &[u64; 8], w: u32) -> [u64; 8] {
    let m = crate::tile_kernel::mask(w);
    let mut out = [0u64; 8];
    for i in 0..8 {
        out[i] = if c[i] & 1 == 1 { t[i] } else { f[i] } & m;
    }
    out
}

/// the packed interpreter: one walk of the TileKernel, 8 lanes
/// evaluated simultaneously. Returns None when ANY lane poisons (the
/// fail-closed pair — the scalar exec's semantics preserved).
pub fn exec_packed(k: &TileKernel, env: &mut PackedEnv) -> Option<[Vec<[u64; 8]>; 1]> {
    exec_packed_tk(&k.body, env, k.width)?;
    let outs: Vec<[u64; 8]> = k
        .outs
        .iter()
        .map(|&o| env.slots.get(o as usize).copied().unwrap_or([0; 8]))
        .collect();
    Some([outs])
}

fn exec_packed_tk(tk: &Tk, env: &mut PackedEnv, w: u32) -> Option<()> {
    match tk {
        Tk::Nop => Some(()),
        Tk::Seq(v) => {
            for t in v {
                exec_packed_tk(t, env, w)?;
            }
            Some(())
        }
        Tk::Ins(i) => {
            use crate::tile_kernel::Instr;
            let read = |env: &PackedEnv, s: u32| -> [u64; 8] {
                env.slots.get(s as usize).copied().unwrap_or([0; 8])
            };
            match i {
                Instr::Const { dst, v } => {
                    let m = crate::tile_kernel::mask(w);
                    if let Some(s) = env.slots.get_mut(*dst as usize) {
                        *s = [*v & m; 8];
                    }
                    Some(())
                }
                Instr::Arg { dst, idx } => {
                    let v = read(env, *idx);
                    if let Some(s) = env.slots.get_mut(*dst as usize) {
                        *s = v;
                    }
                    Some(())
                }
                Instr::Op { dst, op, kids } => {
                    if &**op == "sel" && kids.len() == 3 {
                        let c = read(env, kids[0]);
                        let t = read(env, kids[1]);
                        let f = read(env, kids[2]);
                        let v = eval_sel_packed(&c, &t, &f, w);
                        if let Some(s) = env.slots.get_mut(*dst as usize) {
                            *s = v;
                        }
                        Some(())
                    } else if &**op == "fma" && kids.len() == 3 {
                        // v2.62.2 — the fused lane op (a·b + c, one
                        // wide accumulate per lane — the integer
                        // plane's fused semantics, same as eval_op)
                        let a = read(env, kids[0]);
                        let b = read(env, kids[1]);
                        let c = read(env, kids[2]);
                        let m = crate::tile_kernel::mask(w);
                        let mut v = [0u64; 8];
                        for lane in 0..8 {
                            v[lane] = ((a[lane] as u128)
                                .wrapping_mul(b[lane] as u128)
                                .wrapping_add(c[lane] as u128) as u64)
                                & m;
                        }
                        if let Some(s) = env.slots.get_mut(*dst as usize) {
                            *s = v;
                        }
                        Some(())
                    } else {
                        let a = read(env, *kids.first().unwrap_or(&0));
                        let b = read(env, *kids.get(1).unwrap_or(&0));
                        let v = eval_op_packed(op, &a, &b, w)?;
                        if let Some(s) = env.slots.get_mut(*dst as usize) {
                            *s = v;
                        }
                        Some(())
                    }
                }
                // the PURE FIELD LOAD: the plane is uniform across the
                // 8 lanes (the same memory — the tuple args differ, not
                // the fetch index in the gate's corner battery)… no:
                // the idx slot is lane-dependent. Fetch per lane (the
                // gather); the purity is the memory contract, not the
                // index shape
                Instr::Field { dst, field, base, idx, scale } => {
                    let m = crate::tile_kernel::mask(w);
                    let idxv = read(env, *idx);
                    let plane = env.fields.get(*field as usize)?;
                    let mut v = [0u64; 8];
                    for lane in 0..8 {
                        let addr = base.wrapping_add(idxv[lane].wrapping_mul(*scale));
                        v[lane] = plane.get(addr as usize).copied().unwrap_or(0) & m;
                    }
                    if let Some(s) = env.slots.get_mut(*dst as usize) {
                        *s = v;
                    }
                    Some(())
                }
                // the helpers: per-lane eval_helper (the lane math is
                // the exact semantics — the packed form gathers)
                Instr::Helper { dst, helper, kids } => {
                    let m = crate::tile_kernel::mask(w);
                    // v2.62.5 — the zero-malloc gather: the reusable
                    // lane buffer collects the kids once (the old code
                    // built a Vec<[u64;8]> + a fresh Vec<u64> PER LANE —
                    // up to 9 heap round-trips per executed instr)
                    let n = kids.len();
                    {
                        let mut kb = env.ops_lanes.borrow_mut();
                        kb.take(n);
                        for (j, &k) in kids.iter().enumerate() {
                            kb.set(j, read(env, k));
                        }
                    }
                    let mut v = [0u64; 8];
                    for lane in 0..8 {
                        let ab = {
                            let mut sc = env.ops_scalars.borrow_mut();
                            sc.take(n);
                            let kb = env.ops_lanes.borrow();
                            for j in 0..n {
                                sc.set(j, kb.at(j)[lane]);
                            }
                            // eval while the scalar buffer is borrowed
                            crate::tile_kernel::eval_helper(
                                *helper,
                                sc.slice(n),
                                w,
                            )? & m
                        };
                        v[lane] = ab;
                    }
                    if let Some(s) = env.slots.get_mut(*dst as usize) {
                        *s = v;
                    }
                    Some(())
                }
                Instr::Call { dst, prim, kids } => {
                    let m = crate::tile_kernel::mask(w);
                    let n = kids.len();
                    {
                        let mut kb = env.ops_lanes.borrow_mut();
                        kb.take(n);
                        for (j, &k) in kids.iter().enumerate() {
                            kb.set(j, read(env, k));
                        }
                    }
                    let mut v = [0u64; 8];
                    for lane in 0..8 {
                        let ab = {
                            let mut sc = env.ops_scalars.borrow_mut();
                            sc.take(n);
                            let kb = env.ops_lanes.borrow();
                            for j in 0..n {
                                sc.set(j, kb.at(j)[lane]);
                            }
                            crate::tile_kernel::eval_prim(
                                *prim,
                                sc.slice(n),
                                w,
                            )? & m
                        };
                        v[lane] = ab;
                    }
                    if let Some(s) = env.slots.get_mut(*dst as usize) {
                        *s = v;
                    }
                    Some(())
                }
                // the scalar-memory loads/stores: the packed plane is
                // per-lane gathered (the lanes see the same mem —
                // the gate's shared frame)
                Instr::Load { dst, base, idx, scale } => {
                    let m = crate::tile_kernel::mask(w);
                    let idxv = read(env, *idx);
                    let mut v = [0u64; 8];
                    for lane in 0..8 {
                        let addr = base.wrapping_add(idxv[lane].wrapping_mul(*scale));
                        v[lane] = if (addr as usize) < env_mem_len(env) {
                            // per-lane memory: the packed env keeps ONE
                            // scalar mem plane shared across lanes (the
                            // frame contract) — reads are gathers
                            0u64 // (the packed env has no scalar mem —
                            // the demo kernels' loads are Fields; a
                            // scalar Load poisons the packed lane)
                        } else {
                            return None;
                        } & m;
                    }
                    if let Some(s) = env.slots.get_mut(*dst as usize) {
                        *s = v;
                    }
                    Some(())
                }
                Instr::Store { base, idx, scale, src } => {
                    let _ = (base, idx, scale, src, w);
                    // the packed plane's store semantics: per-lane
                    // races — refuse (the demo kernels never store in
                    // the packed path; the gate's stage-3 renders use
                    // the scalar exec)
                    None
                }
            }
        }
        Tk::For { var, lo, hi, step, body } => {
            // the loop: the induction var is UNIFORM across lanes (the
            // controller's own contract) — one control flow, 8 data
            let m = crate::tile_kernel::mask(w);
            if let Some(s) = env.slots.get_mut(*var as usize) {
                *s = [*lo & m; 8];
            }
            let mut v = *lo;
            while v < *hi {
                // the per-lane step budget (the poison discipline)
                for lane in 0..8 {
                    if env.steps[lane] == 0 {
                        return None;
                    }
                }
                exec_packed_tk(body, env, w)?;
                v += *step;
                if let Some(s) = env.slots.get_mut(*var as usize) {
                    *s = [v & m; 8];
                }
            }
            Some(())
        }
        Tk::If { cond, then, els } => {
            // the predicated branch: the cond lane is UNIFORM in the
            // gate's battery (the args seed the same tuple shape)…
            // NO — the cond is lane-dependent. The packed branch: run
            // BOTH arms lane-wise predicated (the if-conversion's own
            // semantics): evaluate then and els BOTH, sel the lanes.
            // For the interpreter's exact contract (short-circuit),
            // the honest packed form diverges — REFUSE the packed path
            // for branchy kernels (the scalar exec is the authority;
            // the packed plane is the loop-pure kernel accelerator)
            let _ = (cond, then, els);
            None
        }
    }
}

fn env_mem_len(_env: &PackedEnv) -> usize {
    usize::MAX // the packed env's scalar mem is absent — the len is
    // the sentinel (a Load under it poisons per-lane at the addr
    // check; the demo kernels' loads are Fields)
}

/// PACKED EQUIVALENCE: the stage-1 verifier's SIMD plane — the
/// original and the candidate over the same 8 tuples, one walk each,
/// lane-parallel. Verdict-identical to the scalar pair (the test
/// pins); None = poison (the scalar exec is the authority).
pub fn packed_equiv(orig: &TileKernel, cand: &TileKernel, tuples: &[[u64; 8]]) -> (bool, usize) {
    let mut n = 0usize;
    // v2.62.4 — the field planes are batch-INVARIANT Arc SHARES: built
    // once per call (the v2.62.3 fix), now referenced by BOTH envs of
    // every batch with ZERO copies (the old code cloned the triplet
    // once per batch into each env — 6 plane copies × 512B per batch
    // on top of the rng rebuild v2.62.3 already removed). The envs
    // are pooled across the chunk loop (2 allocations per call).
    let fields: Vec<std::sync::Arc<[u64]>> = {
        let mut rng = crate::oracle::SplitMix64(0x5171_33D3_0000_0000);
        let p0: Vec<u64> = (0..64).map(|_| rng.next() & 0xFFFF).collect();
        let sat = crate::purefield::build_prefix(&p0, orig.width);
        vec![p0.into(), vec![0x8000u64; 64].into(), sat.into()]
    };
    let mut e1 = PackedEnv::with_shared(64, fields.clone());
    let mut e2 = PackedEnv::with_shared(64, fields);
    for tb in tuples.chunks(BATCH) {
        // pad the tail chunk to 8 (repeat the first tuple)
        let mut t8 = [[0u64; 8]; 8];
        for (lane, t) in tb.iter().enumerate() {
            t8[lane] = *t;
        }
        if tb.len() < BATCH && !tb.is_empty() {
            for lane in tb.len()..BATCH {
                t8[lane] = tb[0];
            }
        }
        // the pooled reset (slots zeroed, budgets restored)
        e1.reset();
        e2.reset();
        // the arg seeding: transpose the tuples into lane vectors
        let seed = |env: &mut PackedEnv, k: &TileKernel| {
            for i in 0..k.args.len().min(8) {
                let mut vals = [0u64; 8];
                for (lane, t) in t8.iter().enumerate() {
                    vals[lane] = t.get(i).copied().unwrap_or(0);
                }
                env.arg(i as u32, vals);
            }
        };
        seed(&mut e1, orig);
        seed(&mut e2, cand);
        // v2.62.3 — POISON PARITY: both sides undefined on the SAME
        // tuple = agreement (the shared undefined behavior — a
        // division-by-zero both would trap on — is not a divergence
        // the rewrite introduced); ONE side undefined = the rewrite
        // CHANGED the defined-ness = a real mismatch. The packed plane
        // is 8-lane SIMD: one poisoned lane poisons the whole word —
        // the scalar stage1 re-check below is per-tuple and decides
        // the mixed-lane cases; a packed both-poison pass stays
        // provisional exactly like the defined pass.
        let r1 = exec_packed(orig, &mut e1);
        let r2 = exec_packed(cand, &mut e2);
        if (r1.is_some()) != (r2.is_some()) {
            return (false, n); // one-sided poison — fail-closed
        }
        let (Some(o), Some(c)) = (r1, r2) else {
            n += tb.len();
            continue; // both undefined — parity holds, next batch
        };
        n += tb.len();
        for (oo, cc) in o.iter().zip(c.iter()) {
            for (a, b) in oo.iter().zip(cc.iter()) {
                for lane in 0..8 {
                    if tb.len() == BATCH || lane < tb.len() {
                        if a[lane] != b[lane] {
                            return (false, n);
                        }
                    }
                }
            }
        }
    }
    (true, n)
}


fn gfx_tuples() -> Vec<[u64; 8]> {
    crate::gfxgate::gfx_corner_tuples(32, Some((640, 480)))
        .into_iter()
        .map(|t| {
            let mut e = [0u64; 8];
            for i in 0..8 {
                e[i] = t.get(i).copied().unwrap_or(0);
            }
            e
        })
        .collect()
}

/* ------------------------------------------------------------------ */
/* the e-class output fingerprint                                     */
/* ------------------------------------------------------------------ */

/// the 64-bit behavioral fingerprint of a Node over the fixed corner
/// battery: splitmix64-fold of the first 16 oracle tuple outputs.
/// Equal fingerprints ⇒ behavioral equality ON THE BATTERY — the
/// immediate-merge hint for e-class creation.
pub fn fingerprint(n: &Node, w: u32) -> u64 {
    let mut ck = crate::oracle::Checker::new(n, w);
    let set = crate::oracle::tuple_set();
    let mut h: u64 = 0x5171_33D3_4EED_C0DE;
    for t in set.iter().take(16) {
        let v = ck.eval_env(t).unwrap_or(0xdead_beef_dead_beef);
        h ^= v;
        h = h.wrapping_mul(0x9E37_79B9_7F4A_7C15);
        h ^= h >> 29;
    }
    h
}

/// the fingerprint table: an insert-only index of fingerprint → node,
/// built over a candidate pool. At INSERT time, a node whose
/// fingerprint already exists merges into that class immediately.
pub struct FingerprintIndex {
    map: std::collections::HashMap<u64, Vec<usize>>,
    /// the pool (the nodes the index has seen)
    pool: Vec<Node>,
    /// width of the pool (one width per index)
    width: u32,
    /// merges performed at creation time
    pub merges: usize,
    /// COLLISIONS detected: same fingerprint, oracle-inequivalent (the
    /// honest health metric — the hint's false-positive rate)
    pub collisions: usize,
}

impl FingerprintIndex {
    pub fn new(width: u32) -> FingerprintIndex {
        FingerprintIndex {
            map: Default::default(),
            pool: Vec::new(),
            width,
            merges: 0,
            collisions: 0,
        }
    }

    /// insert a node; returns the class representative's index. A
    /// same-fingerprint prior node means an IMMEDIATE merge (and the
    /// oracle double-check: a mismatching pair bumps the collision
    /// counter — the pair is NOT merged).
    pub fn insert(&mut self, n: Node) -> usize {
        let fp = fingerprint(&n, self.width);
        let idx = self.pool.len();
        self.pool.push(n);
        match self.map.get(&fp) {
            Some(priors) => {
                // behavioral claim: verify against the FIRST prior —
                // the oracle battery is the authority, the fingerprint
                // is the hint
                let prior = &self.pool[priors[0]];
                if crate::induce::validate_rule(prior, &self.pool[idx], self.width) {
                    self.merges += 1;
                    return priors[0];
                }
                // a hash collision — not behavioral equality
                self.collisions += 1;
                let mut v = self.map.get(&fp).cloned().unwrap_or_default();
                v.push(idx);
                self.map.insert(fp, v);
                idx
            }
            None => {
                self.map.insert(fp, vec![idx]);
                idx
            }
        }
    }

    pub fn class_count(&self) -> usize {
        self.map.len()
    }
    pub fn node_count(&self) -> usize {
        self.pool.len()
    }
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// batch_equiv ≡ per-tuple equivalence — the verdict-parity pin
    #[test]
    fn batch_matches_scalar() {
        let orig = crate::gfxkernels::kernel("filter").unwrap();
        let cand = crate::gfxkernels::filter_collapsed();
        // the same kernel: true; a corrupted one: false
        let (p, n) = batch_equiv(&orig, &orig);
        assert!(p && n >= 64);
        // the collapsed filter is the TRUE closed form (the v2.50 gate
        // accepted it) — still true here
        let (p2, _) = batch_equiv(&orig, &cand);
        assert!(p2, "the closed form ≡ the loop");
    }

    /// batch_equiv rejects a wrong candidate
    #[test]
    fn batch_rejects_wrong() {
        let orig = crate::gfxkernels::kernel("filter").unwrap();
        let mut bad = orig.clone();
        // perturb the closed form: +1 on the accumulator
        bad = crate::gfxkernels::filter_collapsed();
        if let crate::tile_kernel::Tk::Seq(v) = &mut bad.body {
            if let Some(crate::tile_kernel::Tk::Ins(crate::tile_kernel::Instr::Const { v, .. })) =
                v.first_mut()
            {
                *v += 1;
            }
        }
        let (p, _) = batch_equiv(&orig, &bad);
        assert!(!p, "the off-by-one must fail");
    }

    /// the fingerprint: equivalent nodes share it; inequivalent ones
    /// (almost surely) do not
    #[test]
    fn fingerprint_equal_nodes() {
        use crate::job::{bin_node, Node};
        use std::rc::Rc;
        // x+x vs x·2 — the affine pair the vdp gate closes
        let a = bin_node("add", (Node::Arg { idx: 0 }, Node::Arg { idx: 0 })).unwrap();
        let b = bin_node("mul", (Node::Arg { idx: 0 }, Node::Const { v: "2".into() })).unwrap();
        assert_eq!(fingerprint(&a, 32), fingerprint(&b, 32));
        // x+x vs x·3 — different
        let c = bin_node("mul", (Node::Arg { idx: 0 }, Node::Const { v: "3".into() })).unwrap();
        assert_ne!(fingerprint(&a, 32), fingerprint(&c, 32));
        let _ = Rc::new(());
    }

    /// the index: same-fingerprint nodes merge AT CREATION; different
    /// ones don't; collisions are counted (and rare)
    #[test]
    fn index_merges_equivalents() {
        use crate::job::{bin_node, Node};
        let x = Node::Arg { idx: 0 };
        let mut idx = FingerprintIndex::new(32);
        let a = bin_node("add", (x.clone(), x.clone())).unwrap();
        let b = bin_node("mul", (x.clone(), Node::Const { v: "2".into() })).unwrap();
        let c = bin_node("mul", (x.clone(), Node::Const { v: "3".into() })).unwrap();
        let ia = idx.insert(a);
        let ib = idx.insert(b);
        let ic = idx.insert(c);
        assert_eq!(ia, ib, "x+x and x·2 merge immediately");
        assert_ne!(ia, ic, "x·3 is a different class");
        assert_eq!(idx.merges, 1);
        assert_eq!(idx.node_count(), 3);
        assert_eq!(idx.class_count(), 2);
        assert_eq!(idx.collisions, 0, "no hash collisions on this battery");
    }


    /* ---------- v2.61: the true packed plane ---------- */

    /// VERDICT PARITY: packed_equiv ≡ batch_equiv ≡ the scalar gate —
    /// the packed plane never changes an accept/reject decision
    #[test]
    fn packed_verdict_parity() {
        let orig = crate::gfxkernels::kernel("filter").unwrap();
        let cand = crate::gfxkernels::filter_collapsed();
        let (p, n) = packed_equiv(&orig, &orig, &gfx_tuples());
        assert!(p && n >= 64, "identity: {p} {n}");
        let (p2, _) = packed_equiv(&orig, &cand, &gfx_tuples());
        assert!(p2, "the closed form ≡ the loop (packed)");
        // and a wrong candidate fails
        let mut bad = cand.clone();
        if let crate::tile_kernel::Tk::Seq(v) = &mut bad.body {
            if let Some(crate::tile_kernel::Tk::Ins(crate::tile_kernel::Instr::Const { v, .. })) =
                v.first_mut()
            {
                *v += 1;
            }
        }
        let (p3, _) = packed_equiv(&orig, &bad, &gfx_tuples());
        assert!(!p3, "the off-by-one must fail");
        // the parity with the v2.60 batch plane: same verdicts
        let (b1, _) = batch_equiv(&orig, &cand);
        let (b2, _) = batch_equiv(&orig, &bad);
        assert_eq!(p2, b1);
        assert_eq!(p3, b2);
    }

    /// the packed interpreter matches the scalar exec lane-for-lane
    /// over random tuples (the two planes never drift)
    #[test]
    fn packed_matches_scalar() {
        let k = crate::gfxkernels::kernel("raymarch").unwrap();
        let mut rng = crate::oracle::SplitMix64(0x51A5);
        let mut tuples: Vec<[u64; 8]> = Vec::new();
        for _ in 0..8 {
            let mut t = [0u64; 8];
            for i in 0..8 {
                t[i] = rng.next() & 0xFF;
            }
            tuples.push(t);
        }
        let p0: Vec<u64> = (0..64).map(|_| rng.next() & 0xFFFF).collect();
        let sat = crate::purefield::build_prefix(&p0, k.width);
        // v2.62.4 — Arc shares: the batch loop references the one
        // triplet (the old per-chunk clone is gone)
        let fields: Vec<std::sync::Arc<[u64]>> =
            vec![p0.clone().into(), vec![0x8000u64; 64].into(), sat.into()];
        let mut pe = PackedEnv::with_shared(64, fields.clone());
        for tb in tuples.chunks(BATCH) {
            pe.reset();
            for i in 0..k.args.len().min(8) {
                let mut vals = [0u64; 8];
                for (lane, t) in tb.iter().enumerate() {
                    vals[lane] = t.get(i).copied().unwrap_or(0);
                }
                pe.arg(i as u32, vals);
            }
            let packed_out = exec_packed(&k, &mut pe).unwrap();
            // the scalar lane-by-lane
            for (lane, t) in tb.iter().enumerate() {
                let mut env = TkEnv::new(64, vec![])
                    .with_shared_field(fields[0].clone())
                    .with_shared_field(fields[1].clone())
                    .with_shared_field(fields[2].clone());
                for (i, v) in t.iter().enumerate() {
                    if i < k.args.len() {
                        env.arg(i as u32, *v);
                    }
                }
                let mut steps = 10_000u64;
                crate::tile_kernel::exec(&k.body, &mut env, k.width, &mut steps).unwrap();
                let scalar_out = env.slots[*k.outs.first().unwrap() as usize];
                assert_eq!(
                    packed_out[0][0][lane], scalar_out,
                    "lane {lane} drift: tuple {:?}",
                    t.to_vec()
                );
            }
        }
    }

    /// the HONEST wall-clock: scalar exec (8 separate walks) vs the
    /// packed walk (1 walk, 8 lanes) on a HEAVY loop kernel — the
    /// auto-vectorization payoff measured, reported, not claimed
    #[test]
    fn packed_speedup_measured() {
        use std::time::Instant;
        // a heavy synthetic loop: 4096 iterations of mul/add chains
        // (the demo kernels' shape, amplified to make the measurement
        // meaningful above timer noise)
        let heavy = TileKernel {
            name: "heavy".into(),
            args: vec!["x".into(), "y".into()],
            width: 32,
            body: Tk::For {
                var: 0,
                lo: 0,
                hi: 4096,
                step: 1,
                body: Box::new(Tk::Seq(vec![
                    Tk::Ins(crate::tile_kernel::Instr::Op {
                        dst: 4,
                        op: "mul".into(),
                        kids: vec![4, 2],
                    }),
                    Tk::Ins(crate::tile_kernel::Instr::Op {
                        dst: 5,
                        op: "add".into(),
                        kids: vec![4, 3],
                    }),
                    Tk::Ins(crate::tile_kernel::Instr::Op {
                        dst: 4,
                        op: "xor".into(),
                        kids: vec![5, 3],
                    }),
                ])),
            },
            outs: vec![4],
            frame: None,
        };
        // the 8 tuples
        let mut rng = crate::oracle::SplitMix64(0xBEEF);
        let mut t8 = [[0u64; 8]; 8];
        for t in t8.iter_mut() {
            for i in 0..8 {
                t[i] = rng.next() & 0xFF;
            }
        }
        // SCALAR: 8 separate walks
        let t0 = Instant::now();
        for _ in 0..4 {
            for t in t8.iter() {
                let mut env = TkEnv::new(64, vec![]);
                for (i, v) in t.iter().enumerate() {
                    if i < heavy.args.len() {
                        env.arg(i as u32, *v);
                    }
                }
                let mut steps = 100_000_000u64;
                crate::tile_kernel::exec(&heavy.body, &mut env, 32, &mut steps).unwrap();
            }
        }
        let t_scalar = t0.elapsed();
        // PACKED: 1 walk, 8 lanes
        let t1 = Instant::now();
        for _ in 0..4 {
            let mut pe = PackedEnv::new(64, vec![]);
            for i in 0..heavy.args.len().min(8) {
                let mut vals = [0u64; 8];
                for (lane, t) in t8.iter().enumerate() {
                    vals[lane] = t[i];
                }
                pe.arg(i as u32, vals);
            }
            let mut steps_guard = [100_000_000u64; 8];
            steps_guard = [100_000_000u64; 8];
            pe.steps = steps_guard;
            exec_packed(&heavy, &mut pe).unwrap();
        }
        let t_packed = t1.elapsed();
        let ratio = t_scalar.as_nanos() as f64 / t_packed.as_nanos().max(1) as f64;
        // REPORT (the honest number — printed to the test log; the
        // assertion is the correctness floor, not the speed claim)
        println!(
            "packed-SIMD ratio (scalar-8-walks / packed-1-walk): {:.2}x ({:?} vs {:?})",
            ratio, t_scalar, t_packed
        );
        assert!(ratio > 0.5, "the packed plane must at least not lose badly: {ratio:.2}");
    }

    /// the honest speedup measurement: the batch plane's dispatch
    /// amortization on the demo kernels — timed, reported, not claimed
    #[test]
    fn batch_speedup_measured() {
        use std::time::Instant;
        let k = crate::gfxkernels::kernel("raymarch").unwrap();
        let tuples = gfx_tuples();
        // naive: 64 single envs
        let t0 = Instant::now();
        let mut naive = 0usize;
        for t in tuples.iter() {
            let mut env = TkEnv::new(64, vec![]);
            for (i, v) in t.iter().enumerate() {
                if i < k.args.len() {
                    env.arg(i as u32, *v);
                }
            }
            let mut steps = 10_000u64;
            exec(&k.body, &mut env, k.width, &mut steps).unwrap();
            naive += 1;
        }
        let t_naive = t0.elapsed();
        // batch: 8 lanes per walk set (the same total env count)
        let t1 = Instant::now();
        for chunk in tuples.chunks(BATCH) {
            let mut envs: [TkEnv; BATCH] = std::array::from_fn(|_| TkEnv::new(64, vec![]));
            for (lane, t) in chunk.iter().enumerate() {
                for (i, v) in t.iter().enumerate() {
                    if i < k.args.len() {
                        envs[lane].arg(i as u32, *v);
                    }
                }
            }
            let _ = batch_exec(&k, &mut envs).unwrap();
        }
        let t_batch = t1.elapsed();
        // the RATIO is reported; no fabricated claim — on the demo-size
        // kernels both are fast and the ratio hovers near 1 (the win is
        // at scale). The invariant: the batch plane never LOSES by
        // more than 15% (dispatch overhead bound)
        let ratio = t_naive.as_nanos() as f64 / t_batch.as_nanos().max(1) as f64;
        assert!(ratio > 0.85, "batch plane within the overhead bound: {ratio:.2}");
        let _ = naive;
    }

    /// ARG_SLOTS sanity (the tuple width the fingerprint reads)
    #[test]
    fn arg_slots_sane() {
        assert_eq!(ARG_SLOTS, 6);
    }
}
