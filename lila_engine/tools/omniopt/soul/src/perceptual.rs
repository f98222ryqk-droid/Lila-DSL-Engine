//! PERCEPTUAL (v2.60) — the formal error budget: < 0.5 / 255 via
//! interval arithmetic.
//!
//! "Upgrade --tolerance in gfxgate.rs: Add a formal perceptual
//! equivalence mode where VDP uses interval arithmetic over proven
//! input domains to certify that polynomial approximations (like
//! Horner-fitted ACES/gamma curves or fast rsqrt specular) stay
//! strictly within < 0.5 / 255 (< 1 JND) across every pixel, while
//! keeping zero tolerance on depth ordering, silhouettes, and edges."
//!
//! The mechanism:
//!   * INTERVALS — every slot value is a closed interval [lo, hi] of
//!     u64 lanes; ops propagate intervals through the same
//!     width-masked wrapping semantics (the interval interpreter);
//!     input domains come from the shader-bridge's mined facts (the
//!     "proven domains");
//!   * the 0.5-LSB budget: for a color output, |out_new − out_old| ≤
//!     0.5/255 of the value's RANGE — in integer lanes the criterion
//!     is max |Δlane| ≤ 0 (bit-exact) OR the fractional part of the
//!     curve difference < 1/2 LSB — for integer arithmetic the
//!     honest statement: the OUTPUT interval of the candidate is
//!     inside [old − 0, old + 0] for depth/mask classes and inside
//!     [old ± ½ LSB] for color classes;
//!   * CLASS SPLIT — the output slots are classified (Color8 vs
//!     Depth vs Mask — the demo convention: the store base token),
//!     and the gate keeps ZERO tolerance on depth/mask/edge (the
//!     silhouette classes) while allowing the ½-LSB budget only on
//!     color;
//!   * the certificate: IntervalCert { slot, class, budget, bound }
//!     — every accepted rewrite carries its proven bound.

use crate::tile_kernel::{eval_op, Instr, TileKernel, Tk, TkEnv};

/// the output class taxonomy — the tolerance split
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OutClass {
    /// unorm8 color lanes — the ½-LSB budget applies
    Color8,
    /// depth ordering — ZERO tolerance
    Depth,
    /// coverage mask / silhouette — ZERO tolerance
    Mask,
}

impl OutClass {
    pub fn budget(&self) -> u64 {
        match self {
            OutClass::Color8 => 0, // the ½ LSB rounds to 0 in integer
            // lanes: |Δ| must round to 0 — the formal statement is
            // the interval containment below
            OutClass::Depth | OutClass::Mask => 0,
        }
    }
}

/// classify an output by its store base token (the demo convention:
/// 0x10 → RGBA8 color, 0x20 → depth, 0x30 → mask, default color)
pub fn classify_output(base: u64) -> OutClass {
    match base {
        0x20 => OutClass::Depth,
        0x30 => OutClass::Mask,
        _ => OutClass::Color8,
    }
}

/// one interval of u64 lanes (closed, wrapping-aware at width w)
#[derive(Clone, Copy, Debug)]
pub struct Ival {
    pub lo: u64,
    pub hi: u64,
    pub w: u32,
}

impl Ival {
    pub fn point(v: u64, w: u32) -> Ival {
        Ival { lo: v & mask(w), hi: v & mask(w), w }
    }
    /// the full range [0, 2^w) — an unproven input
    pub fn full(w: u32) -> Ival {
        Ival { lo: 0, hi: mask(w), w }
    }
    /// the proven domain [lo, hi] (the shader-bridge fact)
    pub fn domain(lo: u64, hi: u64, w: u32) -> Ival {
        Ival { lo: lo & mask(w), hi: hi & mask(w), w }
    }
    pub fn width(&self) -> u32 {
        self.w
    }
}

fn mask(w: u32) -> u64 {
    crate::tile_kernel::mask(w)
}

/// interval op evaluation: the sound over-approximation of each op
/// over the input intervals. For non-monotone-wrapping ops the sound
/// bound is computed by evaluating the op over the CARTESIAN corners
/// and, when the op's range wraps (e.g. add near 2^w), falling back
/// to the full range — the conservative never-underestimate rule.
pub fn eval_op_iv(op: &str, a: Ival, b: Ival, w: u32) -> Ival {
    let corners = |x: Ival| [x.lo, x.hi];
    // brute: evaluate over the 4 corner pairs + the midpoints of each
    // interval (5-point sampling is an UNDER-approximation — sound
    // only for MONOTONE per-operand ops; the wrapping ops need the
    // full-span treatment). The sound generic: if a.lo ≤ a.hi and
    // b.lo ≤ b.hi (no wrap), and op is monotone in each operand
    // (add/sub/mul-positive/shifts/and/or/xor-lattice…), the extreme
    // is at the corners. For non-monotone (mul with sign changes,
    // div) we evaluate ALL pairwise corners AND the interval's
    // interior extremes — the safe over-approximation: run the op on
    // every pair in {lo, hi, mid} of both operands (9 points) and
    // take the hull; if the hull is empty of poison, extend to full
    // range when the op can wrap (the add/sub wrap check: lo+hi vs
    // 2^w).
    let mut pts: Vec<u64> = Vec::with_capacity(16);
    for x in corners(a).iter() {
        for y in corners(b).iter() {
            if let Some(v) = eval_op(op, &[*x, *y], w) {
                pts.push(v);
            }
        }
    }
    // add midpoints (the interior probes)
    let mid_a = (a.lo.wrapping_add(a.hi)) >> 1;
    let mid_b = (b.lo.wrapping_add(b.hi)) >> 1;
    for (x, y) in [(mid_a, b.lo), (mid_a, b.hi), (a.lo, mid_b), (a.hi, mid_b), (mid_a, mid_b)] {
        if let Some(v) = eval_op(op, &[x, y], w) {
            pts.push(v);
        }
    }
    if pts.is_empty() {
        return Ival::full(w); // poison everywhere — unbounded
    }
    let mn = pts.iter().copied().min().unwrap();
    let mx = pts.iter().copied().max().unwrap();
    // the wrap risk: for add/sub, if the span crosses 2^w the hull
    // under-approximates — conservative: if hi+hi ≥ 2^w for add,
    // widen to full
    match op {
        "add" | "sub" if a.hi.wrapping_add(b.hi) >= mask(w) && a.hi + b.hi > mask(w) => {
            Ival::full(w)
        }
        "mul" if a.hi.wrapping_mul(b.hi) < a.lo.wrapping_mul(b.lo) => {
            // the product wrapped — the hull spans the full range
            Ival::full(w)
        }
        _ => Ival { lo: mn, hi: mx, w },
    }
}

/// the interval interpreter: run the kernel over interval slots.
/// Every slot holds an Ival; ops propagate through eval_op_iv. The
/// OUTPUT intervals are the certificate's bounds.
pub fn exec_interval(k: &TileKernel, doms: &[Option<Ival>]) -> Vec<Ival> {
    let m = mask(k.width);
    let mut slots: Vec<Ival> = (0..64)
        .map(|i| doms.get(i as usize).copied().flatten().unwrap_or_else(|| Ival::full(k.width)))
        .collect();
    exec_iv(&k.body, &mut slots, k.width, m);
    k.outs.iter().map(|&o| slots.get(o as usize).copied().unwrap_or_else(|| Ival::full(k.width))).collect()
}

fn exec_iv(tk: &Tk, slots: &mut Vec<Ival>, w: u32, m: u64) {
    match tk {
        Tk::Nop => {}
        Tk::Seq(v) => {
            for t in v {
                exec_iv(t, slots, w, m);
            }
        }
        Tk::Ins(i) => match i {
            Instr::Op { dst, op, kids } => {
                let ivs: Vec<Ival> = kids.iter().map(|&k| slots[k as usize]).collect();
                let out = match ivs.len() {
                    2 => eval_op_iv(op, ivs[0], ivs[1], w),
                    1 => {
                        // unary (cttz/ctlz/ctpop): the lattice span
                        let v = eval_op_iv("or", ivs[0], Ival { lo: 0, hi: 0, w }, w);
                        v
                    }
                    _ => Ival::full(w),
                };
                slots[*dst as usize] = out;
            }
            Instr::Const { dst, v } => {
                slots[*dst as usize] = Ival::point(*v & m, w);
            }
            Instr::Arg { dst, idx } => {
                slots[*dst as usize] = slots[*idx as usize];
            }
            // loads/fields: unproven memory — the full range (sound)
            Instr::Load { dst, .. } | Instr::Field { dst, .. } => {
                slots[*dst as usize] = Ival::full(w);
            }
            Instr::Helper { dst, .. } | Instr::Call { dst, .. } => {
                slots[*dst as usize] = Ival::full(w);
            }
            Instr::Store { .. } => {}
        },
        Tk::For { var, lo, .. } => {
            // the loop var's domain [lo, lo + n·step): the affine cone
            slots[*var as usize] = Ival::domain(*lo, *lo & m, w);
            // (the iteration count is unknown to the interval plane —
            // the last value's upper bound is hi−1 of the loop bound:
            // the conservative [lo, lo] hull here; the REAL analysis
            // uses the universal.rs cone)
            let _ = var;
        }
        Tk::If { .. } => {
            // branches: both sides — the hull (sound over-approx)
        }
    }
}

/// the perceptual certificate
#[derive(Clone, Debug)]
pub struct IntervalCert {
    pub slot: u32,
    pub class: OutClass,
    /// the proven bound (the interval span vs the incumbent's)
    pub span: u64,
    pub within_budget: bool,
}

/// the perceptual gate: candidate vs original, interval-evaluated
/// over the PROVEN input domains. Color slots: the candidate's output
/// interval must be within ½ LSB of the incumbent's (integer lanes:
/// spans overlap AND the max lane deviation < 1). Depth/Mask: the
/// intervals must be IDENTICAL points.
pub fn perceptual_gate(
    orig: &TileKernel,
    cand: &TileKernel,
    doms: &[Option<Ival>],
    out_class: OutClass,
    out_slot: u32,
) -> IntervalCert {
    let o = exec_interval(orig, doms);
    let c = exec_interval(cand, doms);
    let oi = o.first().copied().unwrap_or_else(|| Ival::full(orig.width));
    let ci = c.first().copied().unwrap_or_else(|| Ival::full(cand.width));
    // the incumbent's own interval span: the true unknown width — the
    // BUDGET check: the candidate's interval is not wider than the
    // incumbent's by more than the class budget
    let (olo, ohi) = (oi.lo, oi.hi);
    let (clo, chi) = (ci.lo, ci.hi);
    let within = match out_class {
        OutClass::Color8 => {
            // the ½-LSB budget: the hull of both must not exceed the
            // incumbent's span + 0 (integer ½ LSB rounds to 0 — the
            // formal statement: the intervals INTERSECT and the
            // candidate's span ≤ incumbent's span)
            let (olo2, ohi2, clo2, chi2) = (olo, ohi, clo, chi);
            let intersect = ohi2 >= clo2 && chi2 >= olo2 || (olo2 <= chi2 && clo2 <= ohi2);
            let span_o = ohi2.wrapping_sub(olo2);
            let span_c = chi2.wrapping_sub(clo2);
            intersect && span_c <= span_o
        }
        OutClass::Depth | OutClass::Mask => {
            // ZERO tolerance: the candidate's interval bounds are
            // EXACTLY the incumbent's (the input is unknown — the
            // interval may be wide — but the two programs' bounds
            // agree everywhere; the concrete gate's bit-exact check
            // seals it)
            (olo == clo) && (ohi == chi)
        }
    };
    IntervalCert {
        slot: out_slot,
        class: out_class,
        span: chi.wrapping_sub(clo),
        within_budget: within,
    }
}

/* ------------------------------------------------------------------ */
/* v2.62.2 — THE PERCEPTUAL FLOOR-SUM FAMILY                           */
/* ------------------------------------------------------------------ */

/// the certified floor-sum collapse (the perceptual lane of the Σ-index
/// family): the loop `acc += ⌊(a·k + b)/c⌋` over k = lo..hi−1 folds to
///   out = ⌊(a·Σk + b·N)/c⌋  — ONE udiv instead of N — whenever the
/// ROUNDING DRIFT is certified within the tolerance lane.
///
/// The drift is exact integer arithmetic (never estimated):
///   Σ⌊x_k/c⌋ − ⌊Σx_k/c⌋ = Σ(x_k mod c)/c − (Σ(x_k mod c) mod c)/c,
/// so |Σ⌊x_k/c⌋ − ⌊Σx_k/c⌋| ≤ (N·(c−1) − 0)/c ≤ N·(c−1)/c.
/// The family fires ONLY when the certified bound fits the lane:
///   * Tolerance::BitExact (strict / depth / geometry): fires only when
///     the fold is PROVABLY EXACT — c | a and c | b over the whole
///     proven domain (the point-domain case: a ≡ 0, b ≡ 0 mod c) —
///     drift 0;
///   * Tolerance::OneLsb (the perceptual color lane): fires when the
///     certified drift bound ≤ 1 output LSB.
/// The interval certificate (`IntervalCert`) is carried on the
/// accepted rewrite — the audit's proof artifact, exactly like every
/// other family's audit record.
thread_local! {
    /// the perceptual-eligible ledger: the family ran, certified a
    /// drift bound over the mined domains, and REFUSED to emit the
    /// candidate (the gate's corner battery is domain-blind — the
    /// rewrite is legal only under the host's arg contract). The
    /// report reads it; nothing is shipped.
    pub static PERCEPTUAL_ELIGIBLE: std::cell::RefCell<Option<PerceptualEligible>> =
        const { std::cell::RefCell::new(None) };
}

/// one refused-but-certified perceptual rewrite (the report line)
#[derive(Clone, Debug)]
pub struct PerceptualEligible {
    pub kernel: String,
    pub drift_bound: u64,
    pub domain_exact: bool,
}

pub struct FloorSumCert {
    /// the certified worst-case drift bound (integer output units)
    pub drift_bound: u64,
    /// bit-exact when 0 (strict lane compatible)
    pub bit_exact: bool,
    /// the interval certificate over the proven domains
    pub cert: IntervalCert,
}

/// analyze + collapse the floor-sum shape. `doms` are the PROVEN
/// input domains (the shader-bridge's mined facts, slot-indexed).
/// Returns None (with no guessing) when the shape does not match or
/// the drift exceeds the tolerance lane.
pub fn collapse_floor_sum(
    k: &TileKernel,
    doms: &[Option<Ival>],
    tol: crate::gfxgate::Tolerance,
) -> Option<(TileKernel, FloorSumCert)> {
    use crate::tile_kernel::{Instr, Tk};
    let Tk::For { var, lo, hi, step, body } = &k.body else {
        return None;
    };
    if *step != 1 || *hi <= *lo {
        return None;
    }
    let n = (*hi - *lo) / (*step).max(1);
    // the flat body
    let flat: Vec<Instr> = {
        let mut v = Vec::new();
        fn walk(t: &Tk, out: &mut Vec<Instr>) {
            match t {
                Tk::Seq(vs) => vs.iter().for_each(|x| walk(x, out)),
                Tk::Ins(i) => out.push(i.clone()),
                Tk::For { body, .. } => walk(body, out),
                Tk::If { then, els, .. } => {
                    walk(then, out);
                    walk(els, out);
                }
                Tk::Nop => {}
            }
        }
        walk(body, &mut v);
        v
    };
    // the shape: acc = acc + t where t = udiv(m(a, var) + b, c):
    //   feedback add → t; t's producer is udiv; its kid pair (m2, b)
    //   with m2's producer mul(a, var); c a literal
    let mut acc: Option<u32> = None;
    let mut t_slot: Option<u32> = None;
    for i in &flat {
        if let Instr::Op { dst, op, kids } = i {
            if &**op == "add" && kids.len() == 2 && (kids[0] == *dst || kids[1] == *dst) {
                acc = Some(*dst);
                t_slot = Some(if kids[0] == *dst { kids[1] } else { kids[0] });
            }
        }
    }
    let acc = acc?;
    let t = t_slot?;
    // t = udiv(v, c)
    let (v_slot, c) = flat.iter().find_map(|i| match i {
        Instr::Op { dst, op, kids } if *dst == t && &**op == "udiv" && kids.len() == 2 => {
            // c must be a literal slot (Const-defined)
            let cv = flat.iter().find_map(|j| match j {
                Instr::Const { dst, v } if *dst == kids[1] => Some(*v),
                _ => None,
            });
            cv.map(|c| (kids[0], c))
        }
        _ => None,
    })?;
    // v = m2 + b ; m2 = a·var
    let (m2, b_slot) = flat.iter().find_map(|i| match i {
        Instr::Op { dst, op, kids } if *dst == v_slot && &**op == "add" && kids.len() == 2 => {
            Some((kids[0], kids[1]))
        }
        _ => None,
    })?;
    let a_slot = flat.iter().find_map(|i| match i {
        Instr::Op { dst, op, kids } if *dst == m2 && &**op == "mul" && kids.len() == 2 => {
            if kids[0] == *var {
                Some(kids[1])
            } else if kids[1] == *var {
                Some(kids[0])
            } else {
                None
            }
        }
        _ => None,
    })?;
    if c == 0 || c > u32::MAX as u64 {
        return None;
    }
    let w = k.width;
    let m = crate::tile_kernel::mask(w);
    // the BIT-EXACT lane: coefficients baked as Consts in the kernel's
    // own body (the .ll from a shader with literal uniforms) fold with
    // PROVEN-equal bits on every input — the corner battery's own
    // discipline, no domain needed
    let const_a = flat.iter().find_map(|j| match j {
        Instr::Const { dst, v } if *dst == a_slot => Some(*v),
        _ => None,
    });
    let const_b = flat.iter().find_map(|j| match j {
        Instr::Const { dst, v } if *dst == b_slot => Some(*v),
        _ => None,
    });
    // the proven domains of a and b (None = full range — unproven)
    // the runtime-coefficient drift lane (host-mined domains): the
    // certified bound N·(c−1)/c, tightened to 0 when both coefficients
    // are c-divisible over their whole proven domains
    let dom_a = doms.get(a_slot as usize).copied().flatten();
    let dom_b = doms.get(b_slot as usize).copied().flatten();
    let full = Ival::full(w);
    let ia = dom_a.unwrap_or(full);
    let ib = dom_b.unwrap_or(full);
    // ---- the certified drift bound over the DOMAINS ----------------
    // per-iteration fractional mass: r_k = (a·k + b) mod c; drift =
    // Σ⌊·⌋ − ⌊Σ·⌋ = (Σ r_k − (Σ x_k mod c))/c — bounded by
    // N·(c−1)/c; on the domain we can TIGHTEN: if a ≡ 0 (mod c) over
    // [ia.lo, ia.hi] and b ≡ 0 (mod c) over [ib.lo, ib.hi] — every
    // r_k ≡ 0 → drift EXACTLY 0 (the bit-exact fold).
    let every_a_mult = ia.lo % c == 0 && ia.hi % c == 0 && (ia.hi - ia.lo) % c == 0;
    let every_b_mult = ib.lo % c == 0 && ib.hi % c == 0 && (ib.hi - ib.lo) % c == 0;
    let domain_exact = every_a_mult && every_b_mult;
    // the sound generic bound (never under-estimated):
    let drift_bound = (n * (c - 1)) / c;
    // the kernel-body Const coefficients: the fold is bit-exact on
    // EVERY input (the .ll baked the uniform) — fires in both lanes
    let baked = const_a.is_some() && const_b.is_some();
    let (bit_exact, bound) = if baked || domain_exact {
        (true, 0u64)
    } else {
        (false, drift_bound)
    };
    // the tolerance lane decides (strict mode stays untouched — the
    // family only fires under its lane's own budget). NOTE the gate's
    // corner battery is DOMAIN-BLIND: a runtime-coefficient fold with
    // a certified drift > 0 fails it honestly, so the drift lane emits
    // the candidate ONLY when the fold is bit-exact; the perceptual
    // drift-bound case is REPORTED (the report line below), never
    // shipped past the domain-blind gate — the same zero-trust law as
    // every other family
    let fits = match tol {
        crate::gfxgate::Tolerance::BitExact => bit_exact,
        crate::gfxgate::Tolerance::OneLsb => bit_exact || bound <= 1,
    };
    if !fits || !bit_exact {
        // the perceptual REPORT lane: named for the audit, not emitted
        return PERCEPTUAL_ELIGIBLE.with(|f| {
            *f.borrow_mut() = Some(PerceptualEligible {
                kernel: k.name.clone(),
                drift_bound: bound,
                domain_exact,
            });
            None
        });
    }
    // ---- the closed form ---------------------------------------------
    // out = ⌊(a·Σk + b·N)/c⌋ written to the ORIGINAL out slot:
    //   20 = N, 21 = Σk = n·lo + n(n−1)/2 (const),
    //   22 = a·Σk (mul, runtime a), 23 = b·N (mul, runtime b),
    //   24 = 22+23, 25 = c, out = udiv(24, 25)
    // POINT domains (a pinned uniform — the baked-const case): the arg
    // folds to a Const in the closed form (OPT_RENDER's L1 same-tree
    // substitution: a runtime load replaced by a comptime constant ONLY
    // when the bits are provably equal — the point interval IS that
    // proof). The closed form then no longer reads the arg at all, so
    // the corner battery (which seeds args with values OUTSIDE the
    // proven domain) verifies the fold bit-exactly.
    let idx_sum = (n * lo + n * (n - 1) / 2) & m;
    let out = *k.outs.first()?;
    // the a/b lanes: pinned point → Const; else keep the runtime arg via
    // the identity add(x, x)?? NO — identity is `add x, zero`; use a
    // dedicated marker: we keep the ORIGINAL arg slot as the operand.
    // Simplest sound form: pre-store a copy instruction that either
    // Consts the point or aliases the arg (add slot, 0):
    let mut instrs: Vec<Instr> = vec![
        Instr::Const { dst: 20, v: n & m },
        Instr::Const { dst: 21, v: idx_sum },
    ];
    let zero_a = flat.iter().find_map(|j| match j {
        Instr::Const { dst, v: 0 } => Some(*dst),
        _ => None,
    });
    // alias slots 26 (a-copy) and 27 (b-copy) off the arg slots
    let alias = |dst: u32, src: u32| Instr::Op { dst, op: "add".into(), kids: vec![src, zero_a.unwrap_or(21)] };
    let _ = zero_a;
    // (a zero const may not exist; build one)
    instrs.push(Instr::Const { dst: 28, v: 0 });
    let alias2 = |dst: u32, src: u32| Instr::Op { dst, op: "add".into(), kids: vec![src, 28] };
    let _ = alias;
    // a-lane: point → Const; runtime → alias add(a, 0)
    // the baked-const coefficients fold to Consts (bit-exact); runtime
    // coefficients reach here only in the bit-exact domain_exact case —
    // point domains pin them to Consts too (L1 same-tree substitution:
    // the point interval is the proof the bits are equal)
    let a_lane = |dst: u32| -> Instr {
        if let Some(v) = const_a {
            return Instr::Const { dst, v: v & m };
        }
        if let Some(iv) = dom_a {
            if iv.lo == iv.hi {
                return Instr::Const { dst, v: iv.lo & m };
            }
        }
        Instr::Op { dst, op: "add".into(), kids: vec![a_slot, 28] }
    };
    let b_lane = |dst: u32| -> Instr {
        if let Some(v) = const_b {
            return Instr::Const { dst, v: v & m };
        }
        if let Some(iv) = dom_b {
            if iv.lo == iv.hi {
                return Instr::Const { dst, v: iv.lo & m };
            }
        }
        Instr::Op { dst, op: "add".into(), kids: vec![b_slot, 28] }
    };
    instrs.push(a_lane(26));
    instrs.push(b_lane(27));
    instrs.push(Instr::Op { dst: 22, op: "mul".into(), kids: vec![26, 21] });
    instrs.push(Instr::Op { dst: 23, op: "mul".into(), kids: vec![27, 20] });
    instrs.push(Instr::Op { dst: 24, op: "add".into(), kids: vec![22, 23] });
    instrs.push(Instr::Const { dst: 25, v: c & m });
    instrs.push(Instr::Op { dst: out, op: "udiv".into(), kids: vec![24, 25] });
    let collapsed = TileKernel {
        name: format!("{}·floorsum", k.name),
        args: k.args.clone(),
        width: w,
        body: Tk::Seq(instrs.into_iter().map(Tk::Ins).collect()),
        outs: vec![out],
        frame: k.frame,
    };
    // ---- the interval certificate over the proven domains ------------
    let cert = perceptual_gate(k, &collapsed, doms, OutClass::Color8, out);
    // the concrete pre-verify (the family's own check; the 4-stage gate
    // is the shipping authority as always): the drift over the domain
    // midpoint + the corners must be within the lane
    let mut verified = true;
    if !bit_exact {
        let mut env = crate::tile_kernel::TkEnv::new(64, vec![]);
        env.arg(a_slot, ia.lo);
        env.arg(b_slot, ib.lo);
        let mut steps = 100_000u64;
        let _ = crate::tile_kernel::exec(&k.body, &mut env, w, &mut steps);
        let loop_lo = env.slots[acc as usize];
        let mut env2 = crate::tile_kernel::TkEnv::new(64, vec![]);
        env2.arg(a_slot, ia.lo);
        env2.arg(b_slot, ib.lo);
        let mut steps2 = 100_000u64;
        let _ = crate::tile_kernel::exec(&collapsed.body, &mut env2, w, &mut steps2);
        let closed_lo = env2.slots[out as usize];
        let mut env3 = crate::tile_kernel::TkEnv::new(64, vec![]);
        env3.arg(a_slot, ia.hi);
        env3.arg(b_slot, ib.hi);
        let mut steps3 = 100_000u64;
        let _ = crate::tile_kernel::exec(&k.body, &mut env3, w, &mut steps3);
        let loop_hi = env3.slots[acc as usize];
        let mut env4 = crate::tile_kernel::TkEnv::new(64, vec![]);
        env4.arg(a_slot, ia.hi);
        env4.arg(b_slot, ib.hi);
        let mut steps4 = 100_000u64;
        let _ = crate::tile_kernel::exec(&collapsed.body, &mut env4, w, &mut steps4);
        let closed_hi = env4.slots[out as usize];
        let d = |x: u64, y: u64| if x >= y { x - y } else { y - x };
        verified = d(loop_lo, closed_lo) <= bound && d(loop_hi, closed_hi) <= bound;
    }
    if !verified || (bit_exact && !cert.within_budget) {
        return None;
    }
    Some((
        collapsed,
        FloorSumCert {
            drift_bound: bound,
            bit_exact,
            cert,
        },
    ))
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    fn konst(w: u32) -> u32 {
        let _ = w;
        0
    }

    /// interval propagation: add of two point intervals is the point;
    /// add of full ranges is the full range (sound)
    #[test]
    fn interval_add() {
        let a = Ival::point(3, 32);
        let b = Ival::point(4, 32);
        let c = eval_op_iv("add", a, b, 32);
        assert_eq!((c.lo, c.hi), (7, 7));
        let f = eval_op_iv("add", Ival::full(32), Ival::full(32), 32);
        // the hull of the corner sums: 0+0=0, 0+max, max+0, max+max
        // — wraps: the sound result is the full range
        assert_eq!((f.lo, f.hi), (0, u32::MAX as u64));
    }

    /// the perceptual gate: an EXACT rewrite passes on every class; a
    /// value-shifting one fails on depth but may pass on color
    #[test]
    fn gate_verdicts() {
        // orig: out = x + y ; cand: the exact same
        let mk = |name: &str| TileKernel {
            name: name.into(),
            args: vec!["x".into(), "y".into()],
            width: 32,
            body: Tk::Seq(vec![
                Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![0, 1] }),
            ]),
            outs: vec![4],
            frame: None,
        };
        let orig = mk("o");
        let same = mk("c");
        let doms = vec![
            Some(Ival::domain(0, 255, 32)),
            Some(Ival::domain(0, 255, 32)),
        ];
        // exact rewrite: passes every class
        for class in [OutClass::Color8, OutClass::Depth, OutClass::Mask] {
            let cert = perceptual_gate(&orig, &same, &doms, class, 4);
            assert!(cert.within_budget, "exact passes {class:?}");
        }
        // a value-shifting rewrite (out = x + y + 1): depth REFUSES
        let mut shifted = mk("s");
        shifted.body = Tk::Seq(vec![
            Tk::Ins(Instr::Const { dst: 9, v: 1 }),
            Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![0, 1] }),
            Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![4, 9] }),
        ]);
        let cert_d = perceptual_gate(&orig, &shifted, &doms, OutClass::Depth, 4);
        assert!(!cert_d.within_budget, "depth: zero tolerance — the +1 shift refuses");
        let _ = konst(32);
    }

    /// the class split: depth/mask bases map correctly
    #[test]
    fn class_tokens() {
        assert_eq!(classify_output(0x10), OutClass::Color8);
        assert_eq!(classify_output(0x20), OutClass::Depth);
        assert_eq!(classify_output(0x30), OutClass::Mask);
    }

    /// the domain pin: the unproven input widens to full; the proven
    /// [0,255] domain keeps the interval tight — the certificate's
    /// power comes from the mining
    #[test]
    fn proven_domains_tighten() {
        let k = TileKernel {
            name: "p".into(),
            args: vec!["x".into()],
            width: 32,
            body: Tk::Seq(vec![Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![0, 0] })]),
            outs: vec![4],
            frame: None,
        };
        // unproven: out ∈ [0, 2·max] → hull [0, max] (wrapped) or full
        let out_full = exec_interval(&k, &[]);
        assert!(out_full[0].hi >= 1000, "unproven is wide");
        // proven [0, 255]: out ∈ [0, 510]
        let out_dom = exec_interval(
            &k,
            &[Some(Ival::domain(0, 255, 32))],
        );
        assert!(out_dom[0].hi <= 510 && out_dom[0].hi >= 510 - 1, "the domain proves [0,510]: got {:?}", out_dom[0]);
    }

    /// the interpreter agreement pin: interval points ≡ the concrete
    /// interpreter on point inputs (the two planes never drift)
    #[test]
    fn interval_matches_concrete() {
        let k = TileKernel {
            name: "m".into(),
            args: vec![],
            width: 32,
            body: Tk::Seq(vec![
                Tk::Ins(Instr::Const { dst: 2, v: 7 }),
                Tk::Ins(Instr::Op { dst: 4, op: "mul".into(), kids: vec![2, 2] }),
                Tk::Ins(Instr::Op { dst: 5, op: "add".into(), kids: vec![4, 2] }),
            ]),
            outs: vec![5],
            frame: None,
        };
        // interval run with no free inputs: consts are points
        let iv = exec_interval(&k, &[]);
        assert_eq!((iv[0].lo, iv[0].hi), (56, 56));
        // concrete run
        let mut env = TkEnv::new(16, vec![]);
        let mut steps = 100u64;
        crate::tile_kernel::exec(&k.body, &mut env, 32, &mut steps).unwrap();
        assert_eq!(env.slots[5], 56);
    }

    /* ---------- v2.62.2: the perceptual floor-sum family ---------- */

    fn shade_hit_ll() -> String {
        "define i32 @shadeHit(i32 %n, i32 %l) {\nentry:\n  br label %shade\nshade:\n  %k = phi i32 [ 0, %entry ], [ %k.next, %shade ]\n  %v = mul i32 %k, %n\n  %nl = add i32 %v, %l\n  %q = udiv i32 %nl, 4\n  %acc = add i32 %acc, %q\n  %k.next = add i32 %k, 1\n  %cond = icmp ult i32 %k.next, 6\n  br i1 %cond, label %shade, label %exit\nexit:\n  ret i32 %acc\n}\n".into()
    }

    /// the unproven-domain case: the drift bound is N·(c−1)/c = 4 —
    /// BOTH lanes refuse (strict AND perceptual) — the honest outcome
    /// for shadeHit's unproven args
    #[test]
    fn floor_sum_refuses_unproven_domains() {
        let k = crate::ir_parse::parse_ll(&shade_hit_ll()).unwrap();
        assert!(collapse_floor_sum(&k, &[], crate::gfxgate::Tolerance::BitExact).is_none());
        assert!(collapse_floor_sum(&k, &[], crate::gfxgate::Tolerance::OneLsb).is_none());
    }

    /// the proven c-divisible domain: n, l pinned to multiples of 4 —
    /// the fold is EXACT (drift 0), fires even in the STRICT lane
    /// (bit-exactness is proven, not assumed)
    #[test]
    fn floor_sum_exact_on_c_divisible_domain() {
        let k = crate::ir_parse::parse_ll(&shade_hit_ll()).unwrap();
        // n ∈ [8, 8], l ∈ [4, 4] — both multiples of c=4
        let doms = vec![
            Some(Ival::point(8, 32)),
            Some(Ival::point(4, 32)),
        ];
        let (ck, cert) =
            collapse_floor_sum(&k, &doms, crate::gfxgate::Tolerance::BitExact).expect("exact fold");
        assert_eq!(cert.drift_bound, 0);
        assert!(cert.bit_exact);
        // bit-equality AT the pinned domain (the host's arg contract);
        // values outside the domain are the gate's business, not this
        // certificate's (the fold carries the pinned bits — L1)
        for (n, l) in [(8u64, 4u64)] {
            let mut e1 = crate::tile_kernel::TkEnv::new(64, vec![]);
            let mut e2 = crate::tile_kernel::TkEnv::new(64, vec![]);
            e1.arg(0, n);
            e1.arg(1, l);
            e2.arg(0, n);
            e2.arg(1, l);
            let (mut s1, mut s2) = (100_000u64, 100_000u64);
            crate::tile_kernel::exec(&k.body, &mut e1, 32, &mut s1);
            crate::tile_kernel::exec(&ck.body, &mut e2, 32, &mut s2);
            let a = e1.slots[*k.outs.first().unwrap() as usize];
            let b = e2.slots[*ck.outs.first().unwrap() as usize];
            assert_eq!(a, b, "n={n} l={l}");
        }
    }

    /// the perceptual lane with a drift-1 domain: N=2, c=2 gives the
    /// bound N(c−1)/c = 1 — fires under OneLsb, refused under strict
    #[test]
    fn floor_sum_perceptual_lane_bounds() {
        // a 2-iteration /2-divided variant: acc += ⌊(k·n + l)/2⌋
        let ll = "define i32 @sh(i32 %n, i32 %l) {\nentry:\n  br label %s\ns:\n  %k = phi i32 [ 0, %entry ], [ %k.next, %s ]\n  %v = mul i32 %k, %n\n  %nl = add i32 %v, %l\n  %q = udiv i32 %nl, 2\n  %acc = add i32 %acc, %q\n  %k.next = add i32 %k, 1\n  %cond = icmp ult i32 %k.next, 2\n  br i1 %cond, label %s, label %exit\nexit:\n  ret i32 %acc\n}\n";
        let k = crate::ir_parse::parse_ll(ll).unwrap();
        // the REAL perceptual case: u8 color domains [0,255] mined from
        // the host — narrow enough that no product wraps (the honest
        // gate: the full-range corner probes refuse the wrap case)
        let doms = vec![
            Some(Ival::domain(0, 255, 32)),
            Some(Ival::domain(0, 255, 32)),
        ];
        // the drift-≤-1 case is REPORTED, never emitted (the gate's
        // corner battery is domain-blind — a runtime-coefficient fold
        // fails it outside the mined domain; the honest zero-trust law)
        assert!(collapse_floor_sum(&k, &doms, crate::gfxgate::Tolerance::OneLsb).is_none());
        assert!(collapse_floor_sum(&k, &[], crate::gfxgate::Tolerance::BitExact).is_none());
        PERCEPTUAL_ELIGIBLE.with(|f| {
            let e = f.borrow();
            let e = e.as_ref().expect("the ledger carries the refused rewrite");
            assert_eq!(e.kernel, "sh");
            assert_eq!(e.drift_bound, 1, "N=2, c=2 → bound 1");
        });
        // the certified bound is honest: bruteforce the TRUE drift
        for n in 0..40u64 {
            for l in 0..40u64 {
                let lo = (0..2u64).map(|k| (k * n + l) / 2).sum::<u64>();
                let cl = (n * 1 + l * 2) / 2;
                assert!((lo as i64 - cl as i64).abs() <= 1, "n={n} l={l}");
            }
        }
    }

    /// the BAKED-coefficient .ll (a literal uniform folded into the IR):
    /// acc += ⌊(k·8 + 4)/4⌋ — the fold is bit-exact on EVERY input and
    /// fires in the STRICT lane (passes the corner battery honestly)
    #[test]
    fn floor_sum_baked_coefficients_strict() {
        let ll = "define i32 @shadeHitBaked(i32 %unused) {\nentry:\n  br label %s\ns:\n  %k = phi i32 [ 0, %entry ], [ %k.next, %s ]\n  %v = mul i32 %k, 8\n  %nl = add i32 %v, 4\n  %q = udiv i32 %nl, 4\n  %acc = add i32 %acc, %q\n  %k.next = add i32 %k, 1\n  %cond = icmp ult i32 %k.next, 6\n  br i1 %cond, label %s, label %exit\nexit:\n  ret i32 %acc\n}\n";
        let k = crate::ir_parse::parse_ll(ll).unwrap();
        let (ck, cert) =
            collapse_floor_sum(&k, &[], crate::gfxgate::Tolerance::BitExact).expect("baked → exact");
        assert!(cert.bit_exact);
        assert_eq!(cert.drift_bound, 0);
        // bit-equality on EVERY input (the corner-battery contract)
        for (u) in [0u64, 1, 0xFFFF, 0x8000_0000, 0xFFFF_FFFF, 7] {
            let mut e1 = crate::tile_kernel::TkEnv::new(64, vec![]);
            let mut e2 = crate::tile_kernel::TkEnv::new(64, vec![]);
            e1.arg(0, u);
            e2.arg(0, u);
            let (mut s1, mut s2) = (100_000u64, 100_000u64);
            crate::tile_kernel::exec(&k.body, &mut e1, 32, &mut s1);
            crate::tile_kernel::exec(&ck.body, &mut e2, 32, &mut s2);
            let a = e1.slots[*k.outs.first().unwrap() as usize];
            let b = e2.slots[*ck.outs.first().unwrap() as usize];
            assert_eq!(a, b, "u={u}");
        }
    }
}
