//! OmniMath·verify — the differential verifier (the Rust port of
//! `verify.py`).
//!
//! For every kernel: the ORIGINAL program and the STAGED optimized
//! program are evaluated independently on identical inputs drawn from the
//! declared domain plus its boundary shell (where every guarded rewrite
//! is tightest).  The verdict is bit-level: same IEEE-754 binary32 bit
//! pattern, with NaN == NaN (payload-free canonical NaNs).
//!
//! A subset is additionally cross-checked through the EXACT rational
//! evaluator on both sides — the ground truth behind the fast path.

use super::ast::{Node, Program};
use super::corpus::KernelSpec;
use super::eval::{
    eval_exact, eval_program, eval_staged, eval_staged_exact, inline_program, Env,
};
use super::f32 as F;
use super::interval::Iv;
use super::passes::{optimize, Staged};
use super::rng::Mt19937;
use std::collections::HashMap;

pub fn sample_env(
    frame_vars: &[(&str, f64, f64)],
    derived: fn(&mut Env),
    rng: &mut Mt19937,
) -> Env {
    let mut env = Env::new();
    for (name, lo, hi) in frame_vars {
        let v = if lo == hi {
            *lo
        } else {
            F::f32_round(rng.uniform(*lo, *hi))
        };
        env.insert(name.to_string(), v);
    }
    derived(&mut env);
    env
}

/// Boundary-shell vectors: each var independently pinned to an endpoint or
/// a near-zero/-range value; the rest uniform.
pub fn corner_env(
    frame_vars: &[(&str, f64, f64)],
    derived: fn(&mut Env),
    rng: &mut Mt19937,
) -> Env {
    let mut env = Env::new();
    for (name, lo, hi) in frame_vars {
        let pick = rng.randrange(0, 5);
        let v = if lo == hi {
            *lo
        } else if pick == 0 {
            *lo
        } else if pick == 1 {
            *hi
        } else if pick == 2 {
            F::f32_round((lo + hi) / 2.0)
        } else if pick == 3 && *lo < 0.0 && 0.0 < *hi {
            // NOTE: rng.choice is consumed only on this branch (Python
            // short-circuits the same way — stream parity matters)
            F::f32_round(rng.choice(&[0.0, -0.0, 1e-6, -1e-6]))
        } else {
            F::f32_round(rng.uniform(*lo, *hi))
        };
        env.insert(name.to_string(), v);
    }
    derived(&mut env);
    env
}

pub fn pixel_env(pixel_vars: &[(&str, f64, f64)], rng: &mut Mt19937) -> Env {
    let mut env = Env::new();
    for (name, lo, hi) in pixel_vars {
        let v = if lo == hi {
            *lo
        } else {
            F::f32_round(rng.uniform(*lo, *hi))
        };
        env.insert(name.to_string(), v);
    }
    env
}

#[derive(Clone)]
pub struct VerifyResult {
    pub name: String,
    pub n: usize,
    pub n_mismatch: usize,
    pub examples: Vec<String>,
    pub max_ulp: u64,
    pub exact_checked: usize,
    pub exact_mismatch: usize,
    pub before_cost: u32,
    pub prep_cost: u32,
    pub pixel_cost: u32,
    pub kernel_cost: u32,
    pub prep_src: String,
    pub pixel_src: String,
    pub kernel_src: String,
}

impl VerifyResult {
    pub fn ok(&self) -> bool {
        self.n_mismatch == 0 && self.exact_mismatch == 0
    }

    pub fn saved(&self) -> u32 {
        self.before_cost - self.kernel_cost
    }
}

pub struct Verified {
    pub result: VerifyResult,
    pub staged: Staged,
    pub program: Program,
}

/// the verifier's stage map for a spec
pub fn stage_map_for(spec: &KernelSpec) -> HashMap<String, u8> {
    super::corpus::stage_map(spec.frame_vars, spec.pixel_vars)
}

pub fn verify_kernel(
    spec: &KernelSpec,
    n_random: usize,
    n_corner: usize,
    n_exact: usize,
    seed: i64,
) -> Result<Verified, String> {
    let mut rng = Mt19937::seed_int(seed);
    let p = super::parser::parse_program(spec.source)?;
    let domains = super::corpus::domains_for(spec);
    // derived consts get wide honest domains (they are prep outputs)
    let free = p.free_vars();
    let mut domains = domains;
    for (v, lo, hi) in [("oc2", 0.0, 11000.0), ("rb2", 0.0, 1000.0), ("t_base", -70.0, 60.0)] {
        if free.contains(v) && !domains.contains_key(v) {
            domains.insert(
                v.to_string(),
                Iv::new(
                    super::interval::Bound::Fin(super::big::Frac::from_i64(lo as i64)),
                    super::interval::Bound::Fin(super::big::Frac::from_i64(hi as i64)),
                false,
                ),
            );
        }
    }

    let sg = optimize(&p, &domains, &stage_map_for(spec));

    let mut res = VerifyResult {
        name: spec.name.to_string(),
        n: 0,
        n_mismatch: 0,
        examples: Vec::new(),
        max_ulp: 0,
        exact_checked: 0,
        exact_mismatch: 0,
        before_cost: p.cost(),
        prep_cost: 0,
        pixel_cost: 0,
        kernel_cost: 0,
        prep_src: String::new(),
        pixel_src: String::new(),
        kernel_src: String::new(),
    };
    let (pc, xc, kc) = sg.costs();
    res.prep_cost = pc;
    res.pixel_cost = xc;
    res.kernel_cost = kc;
    let zero = Node::constant(0.0);
    res.prep_src = super::ast::program_str(
        &Program { lets: sg.prep.clone(), ret: zero.clone() },
        "    ",
    );
    res.pixel_src = super::ast::program_str(
        &Program { lets: sg.pixel.clone(), ret: zero.clone() },
        "    ",
    );
    res.kernel_src = super::ast::program_str(
        &Program { lets: sg.kernel.clone(), ret: sg.ret.clone() },
        "    ",
    );

    let mut frame_envs: Vec<Env> = Vec::new();
    for _ in 0..n_random {
        frame_envs.push(sample_env(spec.frame_vars, spec.derived, &mut rng));
    }
    for _ in 0..n_corner {
        frame_envs.push(corner_env(spec.frame_vars, spec.derived, &mut rng));
    }

    let mut mism = 0usize;
    let mut maxulp = 0u64;
    for fe in &frame_envs {
        let pe = pixel_env(spec.pixel_vars, &mut rng);
        let mut full = fe.clone();
        for (k, v) in &pe {
            full.insert(k.clone(), *v);
        }
        let a = eval_program(&p, &full);
        let b = eval_staged(&sg.prep, &sg.pixel, &sg.kernel, &sg.ret, fe, &pe);
        res.n += 1;
        if !F::same_bits(a, b) {
            mism += 1;
            if res.examples.len() < 5 {
                res.examples.push(format!(
                    "MISMATCH orig {} opt {} (fe {:?} pe {:?})",
                    a, b, fe, pe
                ));
            }
        } else {
            maxulp = maxulp.max(F::ulp_diff(a, b));
        }
    }

    // exact-rational cross-check on a subset (ground truth, no theorem):
    //   (1) fast(orig) vs exact(orig) — program-level soundness of the
    //       fast path on this kernel's value ranges
    //   (2) exact(orig) vs exact(opt) — ground-truth equivalence
    for fe in frame_envs.iter().take(n_exact / 2) {
        let pe = pixel_env(spec.pixel_vars, &mut rng);
        let mut full = fe.clone();
        for (k, v) in &pe {
            full.insert(k.clone(), *v);
        }
        let af = eval_program(&p, &full);
        let a = eval_exact(&p.ret, &inline_program(&p, &full));
        res.exact_checked += 1;
        if !F::same_bits(af, a) {
            res.exact_mismatch += 1;
            if res.examples.len() < 5 {
                res.examples.push(format!("fast-vs-exact orig {} exact {}", af, a));
            }
        }
        let b = eval_staged_exact(&sg.prep, &sg.pixel, &sg.kernel, &sg.ret, fe, &pe);
        res.exact_checked += 1;
        if !F::same_bits(a, b) {
            res.exact_mismatch += 1;
            if res.examples.len() < 5 {
                res.examples.push(format!("exact-path {} vs {}", a, b));
            }
        }
    }
    res.n_mismatch = mism;
    res.max_ulp = maxulp;
    Ok(Verified { result: res, staged: sg, program: p })
}
