//! OmniMath — the Rust port of the OmniMath v1 tool (omnimath-v1-source).
//!
//! Turns math into a cheaper format that produces the same output: a
//! source-to-source optimizer for strict IEEE-754 binary32 programs.
//! The default pipeline applies ONLY rewrites that provably preserve the
//! output bit patterns — tier A unconditionally, tier G guarded by
//! machine-checked exact interval analysis — and it proves the
//! preservation three ways (the gates):
//!
//!   gate 1 — the fast evaluator (f64 + one rounding) is bit-identical
//!            to the EXACT rational evaluator over adversarial operand
//!            sets (subnormals, overflow boundaries, signed zeros, infs);
//!   gate 2 — the optimizer pipeline on random strict-op programs ×
//!            samples: bit-exact evals, zero mismatches;
//!   gate 3 — the EMITTED code (C99 here; the Python tool used Zig 0.17,
//!            unavailable in this environment) is compiled and
//!            bit-compared against the reference over deterministic
//!            mulberry32-style rays (the same MT19937 stream).
//!
//! Port structure (omnimath-v1 module → Rust file):
//!   f32.py        → f32.rs   (fast + exact evaluators)
//!   ast.py        → ast.rs   (AST, hashing, flop ledger, printer)
//!   parser.py     → parser.rs (C-like front end, exact literals)
//!   interval.py   → interval.rs (the guard source)
//!   passes.py     → passes.rs (fold/CSE/identities/select-elim/DCE/
//!                              stage hoist/invariant split/tier-B)
//!   codegen.py    → eval.rs  (fast + exact tree-walk evaluators)
//!   verify.py     → verify.rs (differential verifier)
//!   emit.py       → emit.rs  (Zig/GLSL/C99 back ends)
//!   corpus.py     → corpus.rs (the 13-kernel MOSAIC corpus)
//!   random.Random → rng.rs   (MT19937, CPython stream parity)
//!   fractions     → big.rs   (minimal bigint + rational, zero deps)
//!
//! The PRNG is stream-compatible with CPython's random.Random(seed), so
//! every gate here runs the IDENTICAL experiment the Python tool ran.

pub mod ast;
pub mod big;
pub mod corpus;
pub mod eval;
pub mod emit;
pub mod f32;
pub mod interval;
pub mod parser;
pub mod passes;
pub mod rng;
pub mod verify;

#[cfg(not(target_arch = "wasm32"))]
pub mod gate3;

pub use ast::{expr_str, program_str, Node, Program};
pub use big::{BigInt, Frac};
pub use corpus::{kernel_by_name, kernels, KernelSpec};
pub use eval::Env;
pub use interval::Iv;
pub use passes::{optimize, Staged};
pub use verify::{verify_kernel, VerifyResult};

use f32 as F;

/// one formatted demo line (the CLI table row)
pub fn demo_line(res: &VerifyResult) -> String {
    // hero48: 10.4 prims visited per pixel — the pixel prelude amortizes
    let amort = res.pixel_cost as f64 / 10.4;
    let total_after = res.kernel_cost as f64 + amort;
    let flag = if res.ok() { "PASS" } else { "FAIL" };
    format!(
        "{:12} {}  per-visit {:3} -> {:6.2} flops (kernel {} + pixel {}/10.4) \
         [prep {}/frame-prim]  samples {} mismatches {} exact {}/{}",
        res.name,
        flag,
        res.before_cost,
        total_after,
        res.kernel_cost,
        res.pixel_cost,
        res.prep_cost,
        res.n,
        res.n_mismatch,
        res.exact_checked,
        res.exact_mismatch
    )
}

/// run the full corpus demo; returns (rows, failures)
pub fn run_corpus(
    n_random: usize,
    n_corner: usize,
    n_exact: usize,
    seed: i64,
) -> Result<(Vec<VerifyResult>, usize), String> {
    let mut rows = Vec::new();
    let mut failures = 0;
    for spec in kernels() {
        let v = verify_kernel(&spec, n_random, n_corner, n_exact, seed)?;
        if !v.result.ok() {
            failures += 1;
        }
        rows.push(v.result);
    }
    Ok((rows, failures))
}

/// TIER B measurement (what breaking the contract would buy): reciprocal-
/// multiply + FMA on the ellipsoid kernel, with the measured ULP
/// histogram.  The camera is placed CLOSE to the surface so the histogram
/// is dominated by hit rays (misses return the constant MISS marker and
/// would hide the drift).  Returns (applied list, histogram, worst, hits).
pub fn tier_b_demo(seed: i64) -> (Vec<String>, Vec<(u64, usize)>, u64, usize) {
    let spec = kernel_by_name("ellipsoid").expect("ellipsoid exists");
    let p = parser::parse_program(spec.source).expect("ellipsoid parses");
    let (p2, applied) = passes::approx_passes(&p);
    let mut rng = rng::Mt19937::seed_int(seed ^ 0xBEEF);
    let mut hist: std::collections::BTreeMap<u64, usize> = Default::default();
    let mut worst = 0u64;
    let n = 200000usize;
    let mut hits = 0usize;
    for _ in 0..n {
        let mut fe = Env::new();
        for (v, lo, hi) in [
            ("k0", 0.3, 3.0),
            ("k1", 0.3, 3.0),
            ("k2", 0.3, 3.0),
            ("lx", -1.5, 1.5),
            ("ly", -1.5, 1.5),
            ("lz", -1.5, 1.5),
            ("r00", -1.0, 1.0),
            ("r01", -1.0, 1.0),
            ("r02", -1.0, 1.0),
            ("r10", -1.0, 1.0),
            ("r11", -1.0, 1.0),
            ("r12", -1.0, 1.0),
            ("r20", -1.0, 1.0),
            ("r21", -1.0, 1.0),
            ("r22", -1.0, 1.0),
        ] {
            fe.insert(v.to_string(), F::f32_round(rng.uniform(lo, hi)));
        }
        let mut pe = Env::new();
        pe.insert("dx".into(), F::f32_round(rng.uniform(-1.8, 1.8)));
        pe.insert("dy".into(), F::f32_round(rng.uniform(-1.8, 1.8)));
        pe.insert("dz".into(), 1.0);
        let mut full = fe.clone();
        for (k, v) in &pe {
            full.insert(k.clone(), *v);
        }
        let a = eval::eval_program(&p, &full);
        let b = eval::eval_program(&p2, &full);
        if !(a != a) && a > -9.9e29 {
            // a real hit, not MISS/NaN
            hits += 1;
        }
        let d = F::ulp_diff(a, b);
        *hist.entry(d).or_insert(0) += 1;
        worst = worst.max(d);
    }
    let mut bins: Vec<(u64, usize)> = hist.into_iter().collect();
    bins.sort_by_key(|(d, _)| std::cmp::Reverse(*d));
    bins.truncate(6);
    (applied, bins, worst, hits)
}

/// the emitted Zig for the flagship kernel (ellipsoid, staged) — the
/// "cheaper format" the tool hands the engine
pub fn flagship_zig() -> Result<String, String> {
    let spec = kernel_by_name("ellipsoid").ok_or("ellipsoid missing")?;
    let p = parser::parse_program(spec.source)?;
    let domains = corpus::domains_for(&spec);
    let stages = corpus::stage_map(spec.frame_vars, spec.pixel_vars);
    let sg = optimize(&p, &domains, &stages);
    let free = p.free_vars();
    let mut frame_inputs: Vec<String> = spec
        .frame_vars
        .iter()
        .filter(|(v, _, _)| *v != "_rb")
        .map(|(v, _, _)| v.to_string())
        .collect();
    for v in ["oc2", "rb2", "t_base"] {
        if free.contains(v) {
            frame_inputs.push(v.to_string());
        }
    }
    let pix_inputs: Vec<String> =
        spec.pixel_vars.iter().map(|(v, _, _)| v.to_string()).collect();
    emit::emit_staged(&sg, "mosaic_ellipsoid", &frame_inputs, &pix_inputs, emit::Lang::Zig)
}

/// the corpus verification report (markdown, Python report shape)
pub fn report_md(rows: &[VerifyResult], n_random: usize, n_corner: usize, n_exact: usize, seed: i64) -> String {
    let mut lines = vec![
        "# OmniMath verification report".to_string(),
        String::new(),
        format!(
            "samples per kernel: {} random + {} boundary-shell, exact-path cross-check {}, seed {}",
            n_random, n_corner, n_exact, seed
        ),
        String::new(),
        "| kernel | before (flops/visit) | kernel after | pixel prelude | prep | verdict | samples | max ULP |".to_string(),
        "|---|---|---|---|---|---|---|---|".to_string(),
    ];
    for r in rows {
        let verdict = if r.ok() { "BIT-EXACT" } else { "FAIL" };
        lines.push(format!(
            "| {} | {} | {} | {} | {} | {} | {} | {} |",
            r.name, r.before_cost, r.kernel_cost, r.pixel_cost, r.prep_cost,
            verdict, r.n, r.max_ulp
        ));
    }
    lines.push(String::new());
    lines.push("Verdict = identical IEEE-754 binary32 output bits on every sample (NaN-equals-NaN), cross-checked through the exact rational evaluator.  Prep/pixel costs are outside the per-visit path (per frame-prim / per pixel).".to_string());
    lines.join("\n")
}

// ---------------------------------------------------------------------------
// gate 1: fast f32 ops MUST be bit-identical to the exact rational ops,
// over adversarial operand sets (extreme exponents, subnormals,
// overflow/underflow boundaries, zeros, infs).  Same seed and the same
// consumption pattern as the Python gate — the identical experiment.

fn f32_values(n: usize, rng: &mut rng::Mt19937) -> Vec<f64> {
    let mut vals = Vec::with_capacity(n);
    for _ in 0..n {
        let kind = rng.randrange(0, 8);
        let x = match kind {
            0 => rng.uniform(-1.0, 1.0),
            1 => rng.uniform(-1e30, 1e30),
            2 => rng.uniform(-1e-30, 1e-30),
            3 => rng::ldexp(rng.uniform(-1.0, 1.0), rng.randrange(-149, 128) as i32),
            4 => rng::ldexp(rng.getrandbits(24) as f64, rng.randrange(-149, 105) as i32),
            5 => rng.choice(&[
                0.0,
                -0.0,
                F::F32_MAX,
                -F::F32_MAX,
                5.877471754111438e-39,
            ]),
            6 => rng::ldexp(
                rng.uniform(0.9999, 1.0001),
                rng.choice(&[100i32, 120, 126, 127]),
            ),
            _ => rng::ldexp(
                (rng.getrandbits(23) | (1 << 23)) as f64,
                rng.randrange(-149, 128) as i32,
            ),
        };
        vals.push(F::f32_round(x));
    }
    vals
}

/// gate 1 with a tunable value count (the Python gate uses 4000)
pub fn gate1(n_values: usize) -> (usize, usize) {
    let mut rng = rng::Mt19937::seed_int(20261109);
    let mut vals = f32_values(n_values, &mut rng);
    let specials = [
        0.0,
        -0.0,
        F::INF,
        F::NINF,
        F::NAN,
        F::F32_MAX,
        -F::F32_MAX,
        1.1754943508222875e-38,
        1.1754942106924411e-38, // min normal / min subnormal
        5.877471754111438e-39,  // halfway-ish subnormal
    ];
    let specials_vec: Vec<f64> = specials.to_vec();
    let mut all = specials_vec.clone();
    all.append(&mut vals);
    let vals = all;

    type FastFn = fn(f64, f64) -> f64;
    type ExactFn = fn(f64, f64) -> f64;
    let ops: [(&str, FastFn, ExactFn); 4] = [
        ("add", F::add as FastFn, F::xadd as ExactFn),
        ("sub", F::sub as FastFn, F::xsub as ExactFn),
        ("mul", F::mul as FastFn, F::xmul as ExactFn),
        ("div", F::div as FastFn, F::xdiv as ExactFn),
    ];
    let mut mismatches = 0usize;
    let mut checked = 0usize;
    for (_name, fast, exact) in ops {
        for &a in &vals {
            // stride 7 to keep the O(n^2) sane (Python: vals[::7])
            for &b in vals.iter().step_by(7) {
                let got = fast(a, b);
                let want = exact(a, b);
                checked += 1;
                if !F::same_bits(got, want) {
                    mismatches += 1;
                    if mismatches <= 5 {
                        eprintln!("MISMATCH ({a}, {b}): fast={got} exact={want}");
                    }
                }
            }
        }
    }
    // sqrt on non-negative + negatives
    let mut with_nan = vals.clone();
    with_nan.push(F::NAN);
    for &a in &with_nan {
        let got = F::sqrt(a);
        let want = F::xsqrt(a);
        checked += 1;
        if !F::same_bits(got, want) {
            mismatches += 1;
            if mismatches <= 10 {
                eprintln!("MISMATCH sqrt({a}): fast={got} exact={want}");
            }
        }
    }
    // min/max agree by construction; spot-check
    for (i, &a) in vals.iter().enumerate().take(200) {
        for &b in vals.iter().take(200) {
            let _ = i;
            if !F::same_bits(F::amin(a, b), F::xmin(a, b)) {
                mismatches += 1;
            }
            if !F::same_bits(F::amax(a, b), F::xmax(a, b)) {
                mismatches += 1;
            }
            checked += 2;
        }
    }
    (checked, mismatches)
}

// ---------------------------------------------------------------------------
// gate 2: optimizer soundness on random programs (the Python generator,
// consuming the same stream in the same order — the identical programs)

const GATE2_CONSTS: [f64; 17] = [
    0.0, -0.0, 1.0, -1.0, 0.5, 2.0, -2.0, 0.25, 4.0, 1e-7, -1e-7, 1e7, -1e7,
    3.14159, 100.0, -100.0, 0.1,
];

const GATE2_OPS: [&str; 11] = [
    "+", "-", "*", "/", "sqrt", "min", "max", "copysign", "sel", "neg", "abs",
];

const GATE2_CMPS: [ast::CmpOp; 6] = [
    ast::CmpOp::Lt,
    ast::CmpOp::Le,
    ast::CmpOp::Gt,
    ast::CmpOp::Ge,
    ast::CmpOp::Eq,
    ast::CmpOp::Ne,
];

const GATE2_CMPS_ORDERED: [ast::CmpOp; 4] = [
    ast::CmpOp::Lt,
    ast::CmpOp::Le,
    ast::CmpOp::Gt,
    ast::CmpOp::Ge,
];

fn rand_expr(rng: &mut rng::Mt19937, vars: &[String], depth: i32) -> Node {
    if depth <= 0 || rng.random() < 0.18 {
        if rng.random() < 0.5 {
            let v = rng.choice(vars);
            return Node::Var(v.clone());
        }
        let c = rng.choice(&GATE2_CONSTS);
        return Node::constant(c);
    }
    let op = rng.choice(&GATE2_OPS);
    match op {
        "+" | "-" | "*" | "/" | "min" | "max" | "copysign" => {
            let bin = match op {
                "+" => ast::BinOp::Add,
                "-" => ast::BinOp::Sub,
                "*" => ast::BinOp::Mul,
                "/" => ast::BinOp::Div,
                "min" => ast::BinOp::Min,
                "max" => ast::BinOp::Max,
                _ => ast::BinOp::Copysign,
            };
            let a = rand_expr(rng, vars, depth - 1);
            let b = rand_expr(rng, vars, depth - 1);
            Node::Bin(bin, Box::new(a), Box::new(b))
        }
        "sqrt" => Node::Un(ast::UnOp::Sqrt, Box::new(rand_expr(rng, vars, depth - 1))),
        "neg" => Node::Un(ast::UnOp::Neg, Box::new(rand_expr(rng, vars, depth - 1))),
        "abs" => Node::Un(ast::UnOp::Abs, Box::new(rand_expr(rng, vars, depth - 1))),
        // sel
        _ => {
            let a = rand_expr(rng, vars, depth - 1);
            let b = rand_expr(rng, vars, depth - 1);
            let c = rand_expr(rng, vars, depth - 1);
            let d = rand_expr(rng, vars, depth - 1);
            let cop = rng.choice(&GATE2_CMPS);
            let mut cmp_ = Node::Cmp(cop, Box::new(c), Box::new(d));
            if rng.random() < 0.3 {
                let c2 = rand_expr(rng, vars, depth - 1);
                let d2 = rand_expr(rng, vars, depth - 1);
                let cop2 = rng.choice(&GATE2_CMPS_ORDERED);
                cmp_ = Node::And(
                    Box::new(cmp_),
                    Box::new(Node::Cmp(cop2, Box::new(c2), Box::new(d2))),
                );
            }
            Node::Sel(Box::new(cmp_), Box::new(a), Box::new(b))
        }
    }
}

fn rand_program(rng: &mut rng::Mt19937) -> Program {
    let mut pool: Vec<String> =
        ["a", "b", "x", "y"].iter().map(|s| s.to_string()).collect();
    let mut lets = Vec::new();
    let n_lets = rng.randrange(0, 4);
    for i in 0..n_lets {
        let depth = rng.randrange(2, 5) as i32;
        let e = rand_expr(rng, &pool, depth);
        lets.push(ast::Let { name: format!("v{}", i), expr: e });
        pool.push(format!("v{}", i));
    }
    let depth = rng.randrange(2, 6) as i32;
    let ret = rand_expr(rng, &pool, depth);
    Program { lets, ret }
}

fn gate2_domains() -> std::collections::HashMap<String, Iv> {
    let mut m = std::collections::HashMap::new();
    for v in ["a", "b", "x", "y"] {
        m.insert(
            v.to_string(),
            Iv::new(
                interval::Bound::Fin(Frac::from_int(-3)),
                interval::Bound::Fin(Frac::from_int(3)),
                false,
            ),
        );
    }
    m
}

fn gate2_sample(rng: &mut rng::Mt19937, vars: &[&str]) -> Env {
    let mut env = Env::new();
    for v in vars {
        let r = rng.uniform(-3.0, 3.0);
        env.insert(v.to_string(), F::f32_round(r));
    }
    env
}

fn gate2_corner(rng: &mut rng::Mt19937, vars: &[&str]) -> Env {
    let picks = [3.0, -3.0, 0.0, -0.0, F::f32_round(1e-7), F::f32_round(-1e-7)];
    let mut env = Env::new();
    for v in vars {
        let pick = rng.randrange(0, 6) as usize;
        env.insert(v.to_string(), picks[pick]);
    }
    env
}

/// gate 2 body: n_prog random programs × n_samples + 150 corner samples
/// each; returns the mismatch count
pub fn gate2(n_prog: usize, n_samples: usize) -> (usize, String) {
    let mut rng = rng::Mt19937::seed_int(0xA11CE);
    let dom = gate2_domains();
    let mut stages = std::collections::HashMap::new();
    stages.insert("a".to_string(), 0u8);
    stages.insert("b".to_string(), 0u8);
    stages.insert("x".to_string(), 1u8);
    stages.insert("y".to_string(), 1u8);
    let mut mism_total = 0usize;
    let mut first_mismatch_report = String::new();
    for i in 0..n_prog {
        let p = rand_program(&mut rng);
        // (Python caught RecursionError here; the Rust generator's depth
        // caps make the pipeline total — no pathological depths exist)
        let sg = passes::optimize(&p, &dom, &stages);
        for _ in 0..n_samples {
            let fe = gate2_sample(&mut rng, &["a", "b"]);
            let pe = gate2_sample(&mut rng, &["x", "y"]);
            let mut full = fe.clone();
            for (k, v) in &pe {
                full.insert(k.clone(), *v);
            }
            let want = eval::eval_program(&p, &full);
            let got = eval::eval_staged(&sg.prep, &sg.pixel, &sg.kernel, &sg.ret, &fe, &pe);
            if !F::same_bits(want, got) {
                mism_total += 1;
                if mism_total <= 3 && first_mismatch_report.is_empty() {
                    first_mismatch_report = format!(
                        "prog {}: MISMATCH {} vs {}\nfe={:?}\npe={:?}\n--- staged:\n{}\nprep:\n{}\npixel:\n{}\nkernel:\n{}",
                        i,
                        want,
                        got,
                        fe,
                        pe,
                        program_str(&p, "    "),
                        program_str(&Program { lets: sg.prep.clone(), ret: Node::constant(0.0) }, "    "),
                        program_str(&Program { lets: sg.pixel.clone(), ret: Node::constant(0.0) }, "    "),
                        program_str(&Program { lets: sg.kernel.clone(), ret: sg.ret.clone() }, "    ")
                    );
                }
            }
        }
        for _ in 0..150 {
            let fe = gate2_corner(&mut rng, &["a", "b"]);
            let pe = gate2_corner(&mut rng, &["x", "y"]);
            let mut full = fe.clone();
            for (k, v) in &pe {
                full.insert(k.clone(), *v);
            }
            let want = eval::eval_program(&p, &full);
            let got = eval::eval_staged(&sg.prep, &sg.pixel, &sg.kernel, &sg.ret, &fe, &pe);
            if !F::same_bits(want, got) {
                mism_total += 1;
                if mism_total <= 3 && first_mismatch_report.is_empty() {
                    first_mismatch_report = format!(
                        "prog {} CORNER: MISMATCH {} vs {}\nfe={:?}\npe={:?}\n--- staged:\n{}\nprep:\n{}\npixel:\n{}\nkernel:\n{}",
                        i,
                        want,
                        got,
                        fe,
                        pe,
                        program_str(&p, "    "),
                        program_str(&Program { lets: sg.prep.clone(), ret: Node::constant(0.0) }, "    "),
                        program_str(&Program { lets: sg.pixel.clone(), ret: Node::constant(0.0) }, "    "),
                        program_str(&Program { lets: sg.kernel.clone(), ret: sg.ret.clone() }, "    ")
                    );
                }
            }
        }
    }
    (mism_total, first_mismatch_report)
}

// ---------------------------------------------------------------------------
// tests — the unit battery (run_all.py's classes) + the three gates

#[cfg(test)]
mod tests {
    use super::*;

    /* ---- f32 unit battery (TestF32) ---- */

    #[test]
    fn round_f32_basics() {
        let fr = parser::parse_num("0.1").unwrap();
        assert_eq!(F::round_f32(&F::frac_of_f64(fr)), F::f32_round(0.1));
        // Fraction(1, 3) — 1/3 as an exact rational
        let third = Frac::new(BigInt::from_i64(1), BigInt::from_i64(3));
        assert_eq!(F::round_f32(&third), F::f32_round(1.0 / 3.0));
        let big = BigInt::from_i64(1).shl(200);
        let fr_big = Frac { n: big.clone(), d: BigInt::from_i64(1) };
        assert_eq!(F::round_f32(&fr_big), F::INF);
        let fr_neg = Frac { n: big.neg(), d: BigInt::from_i64(1) };
        assert_eq!(F::round_f32(&fr_neg), F::NINF);
    }

    #[test]
    fn signed_zeros() {
        assert_eq!(F::xadd(-0.0, -0.0), -0.0);
        assert_eq!(F::xadd(-0.0, 0.0), 0.0);
        assert!(F::same_bits(F::xmul(-0.0, -1.0), 0.0));
        assert!(F::same_bits(F::xmul(-0.0, 1.0), -0.0));
        assert!(F::same_bits(F::xdiv(-0.0, 1.0), -0.0));
        assert!(F::same_bits(F::xdiv(1.0, -0.0), F::NINF));
    }

    #[test]
    fn sqrt_exact() {
        let mut rng = rng::Mt19937::seed_int(9);
        for _ in 0..3000 {
            let x = F::f32_round((rng.uniform(0.0, 1e3).abs()) + 1e-30);
            assert!(
                F::same_bits(F::sqrt(x), F::xsqrt(x)),
                "sqrt mismatch at {x}"
            );
        }
        assert!(F::same_bits(F::sqrt(-1.0), F::NAN));
        assert!(F::same_bits(F::sqrt(-0.0), -0.0));
    }

    /* ---- parser battery (TestParser) ---- */

    #[test]
    fn parser_precedence_and_grouping() {
        let p = parser::parse_program("ret a*b + c*d").unwrap();
        // (a*b) + (c*d)
        match &p.ret {
            Node::Bin(ast::BinOp::Add, a, b) => {
                assert!(matches!(a.as_ref(), Node::Bin(ast::BinOp::Mul, ..)));
                assert!(matches!(b.as_ref(), Node::Bin(ast::BinOp::Mul, ..)));
            }
            other => panic!("expected add of muls, got {:?}", other.op_name()),
        }
        // left associativity: a*b*lx -> ((a*b)*lx)
        let p2 = parser::parse_program("ret a*b*lx").unwrap();
        match &p2.ret {
            Node::Bin(ast::BinOp::Mul, a, _) => {
                assert!(matches!(a.as_ref(), Node::Bin(ast::BinOp::Mul, ..)));
                if let Node::Bin(_, aa, _) = a.as_ref() {
                    assert!(matches!(aa.as_ref(), Node::Var(v) if v == "a"));
                }
            }
            _ => panic!("expected mul chain"),
        }
    }

    #[test]
    fn parser_literals_and_builtins() {
        let p = parser::parse_program("ret min(sqrt(x), copysign(y, -1.0e30))").unwrap();
        match &p.ret {
            Node::Bin(ast::BinOp::Min, _, b) => {
                assert!(matches!(b.as_ref(), Node::Bin(ast::BinOp::Copysign, ..)));
                if let Node::Bin(_, _, bb) = b.as_ref() {
                    assert!(matches!(bb.as_ref(), Node::Un(ast::UnOp::Neg, ..)));
                }
            }
            _ => panic!("expected min root"),
        }
    }

    #[test]
    fn lets_and_ret() {
        let p = parser::parse_program("let t = a*b; ret t*t").unwrap();
        assert_eq!(p.lets.len(), 1);
        assert!(parser::parse_program("let x = 1.0;").is_err());
    }

    /* ---- passes battery (TestPasses) ---- */

    fn optimize_src(src: &str, stages: &[(&str, u8)]) -> Staged {
        let p = parser::parse_program(src).unwrap();
        let mut sm = std::collections::HashMap::new();
        for (k, v) in stages {
            sm.insert(k.to_string(), *v);
        }
        optimize(&p, &Default::default(), &sm)
    }

    fn staged_flat_str(sg: &Staged) -> String {
        let mut lets = sg.prep.clone();
        lets.extend(sg.pixel.iter().cloned());
        lets.extend(sg.kernel.iter().cloned());
        program_str(&Program { lets, ret: sg.ret.clone() }, "    ")
    }

    #[test]
    fn cse_extracts_shared_power() {
        let sg = optimize_src("let t = x*x; ret t*t + t*x", &[("x", 1)]);
        let src = staged_flat_str(&sg);
        // the square x*x must be computed ONCE (shared by t, t*t, t*x)
        assert_eq!(src.matches("x * x").count(), 1);
        // x is a pixel var: the whole program lands in the pixel prelude
        let (pc, xc, kc) = sg.costs();
        assert_eq!(kc, 0, "kernel cost");
        assert_eq!(xc, 4, "pixel cost: square + t*t + t*x + add");
        let _ = pc;
    }

    #[test]
    fn identity_guards() {
        // x - x folds to +0 ONLY on a finite (NaN/inf-free) domain
        let p = parser::parse_program("ret a - a").unwrap();
        let mut bounded = std::collections::HashMap::new();
        bounded.insert(
            "a".to_string(),
            Iv::new(
                interval::Bound::Fin(Frac::from_int(-100)),
                interval::Bound::Fin(Frac::from_int(100)),
                false,
            ),
        );
        let p1 = passes::identities(&p, &bounded);
        assert_eq!(program_str(&p1, "    "), "    ret 0.0");

        let open = std::collections::HashMap::new();
        let p2 = passes::identities(&p, &open);
        assert_eq!(program_str(&p2, "    "), "    ret (a - a)");
    }

    #[test]
    fn x_minus_zero_exact_everywhere() {
        let p = parser::parse_program("ret a - 0.0").unwrap();
        let open = std::collections::HashMap::new();
        let out = passes::identities(&p, &open);
        assert_eq!(program_str(&out, "    "), "    ret a");
    }

    #[test]
    fn select_elim_by_interval() {
        let sg = optimize_src("ret a < -100.0 ? 1.0 : 2.0", &[("a", 0)]);
        let p = parser::parse_program("ret a < -100.0 ? 1.0 : 2.0").unwrap();
        let mut dom = std::collections::HashMap::new();
        dom.insert(
            "a".to_string(),
            Iv::new(
                interval::Bound::Fin(Frac::from_int(0)),
                interval::Bound::Fin(Frac::from_int(10)),
                false,
            ),
        );
        let mut stages = std::collections::HashMap::new();
        stages.insert("a".to_string(), 0u8);
        let sg = optimize(&p, &dom, &stages);
        let mut lets = sg.prep.clone();
        lets.extend(sg.kernel.iter().cloned());
        let src = program_str(&Program { lets, ret: sg.ret.clone() }, "    ");
        assert!(src.contains("2.0"), "{}", src);
        assert!(!src.contains("1.0"), "{}", src);
        let _ = sg;
    }

    #[test]
    fn select_elim_never_fires_on_open_domain() {
        let p = parser::parse_program("ret a < -100.0 ? 1.0 : 2.0").unwrap();
        let open = std::collections::HashMap::new();
        let mut stages = std::collections::HashMap::new();
        stages.insert("a".to_string(), 0u8);
        let sg = optimize(&p, &open, &stages);
        let mut lets = sg.prep.clone();
        lets.extend(sg.kernel.iter().cloned());
        let src = program_str(&Program { lets, ret: sg.ret.clone() }, "    ");
        assert!(src.contains("1.0"), "the select survives: {}", src);
    }

    #[test]
    fn stage_extraction() {
        let p = parser::parse_program("let t = (k0*lx + k1*ly)*dx; ret t/dz").unwrap();
        let mut stages = std::collections::HashMap::new();
        for v in ["k0", "k1", "lx", "ly"] {
            stages.insert(v.to_string(), 0u8);
        }
        for v in ["dx", "dz"] {
            stages.insert(v.to_string(), 1u8);
        }
        let sg = optimize(&p, &Default::default(), &stages);
        assert!(
            sg.prep.iter().any(|l| l.name.starts_with('w')),
            "prep must carry split-out w bindings: {:?}",
            sg.prep.iter().map(|l| l.name.clone()).collect::<Vec<_>>()
        );
        let (pc, xc, kc) = sg.costs();
        assert_eq!(kc, 2, "kernel: t = w*dx (1) + t/dz (1)");
        let _ = (pc, xc);
    }

    #[test]
    fn hoist_exactness_smoke() {
        // staged program must match the flat original bit-for-bit
        let p = parser::parse_program(
            "let dlx = r00*dx + r01*dy + r02*dz;\n\
             let C = k0*lx*lx - 1.0;\n\
             let A = k0*dlx*dlx;\n\
             let hh = k0*lx*dlx;\n\
             let disc = hh*hh - A*C;\n\
             ret disc < 0.0 ? -1.0e30 : 0.0 - hh/dlx",
        )
        .unwrap();
        let mut dom = std::collections::HashMap::new();
        for (v, lo, hi) in
            [("k0", 1i64, 10i64), ("r00", -1, 1), ("r01", -1, 1), ("r02", -1, 1)]
        {
            dom.insert(
                v.to_string(),
                Iv::new(
                    interval::Bound::Fin(Frac::from_int(lo)),
                    interval::Bound::Fin(Frac::from_int(hi)),
                    false,
                ),
            );
        }
        let mut stages = std::collections::HashMap::new();
        for v in ["k0", "lx", "r00", "r01", "r02"] {
            stages.insert(v.to_string(), 0u8);
        }
        for v in ["dx", "dy", "dz"] {
            stages.insert(v.to_string(), 1u8);
        }
        let sg = optimize(&p, &dom, &stages);
        let mut rng = rng::Mt19937::seed_int(5);
        for _ in 0..3000 {
            let mut fe = Env::new();
            fe.insert("k0".into(), F::f32_round(rng.uniform(0.1, 10.0)));
            fe.insert("lx".into(), F::f32_round(rng.uniform(-5.0, 5.0)));
            fe.insert("r00".into(), F::f32_round(rng.uniform(-1.0, 1.0)));
            fe.insert("r01".into(), F::f32_round(rng.uniform(-1.0, 1.0)));
            fe.insert("r02".into(), F::f32_round(rng.uniform(-1.0, 1.0)));
            let mut pe = Env::new();
            pe.insert("dx".into(), F::f32_round(rng.uniform(-2.0, 2.0)));
            pe.insert("dy".into(), F::f32_round(rng.uniform(-2.0, 2.0)));
            pe.insert("dz".into(), 1.0);
            let mut full = fe.clone();
            for (k, v) in &pe {
                full.insert(k.clone(), *v);
            }
            let a = eval::eval_program(&p, &full);
            let b = eval::eval_staged(&sg.prep, &sg.pixel, &sg.kernel, &sg.ret, &fe, &pe);
            assert!(F::same_bits(a, b), "full={full:?} orig={a} opt={b}");
        }
    }

    /* ---- corpus battery (TestCorpus) ---- */

    #[test]
    fn all_kernels_parse_and_shrink_or_hold() {
        for spec in kernels() {
            let p = parser::parse_program(spec.source)
                .unwrap_or_else(|e| panic!("{}: {}", spec.name, e));
            // the unit test uses the RAW declared bounds (Python
            // Fraction(lo), Fraction(hi) on plain doubles)
            let mut dom = std::collections::HashMap::new();
            for (name, lo, hi) in spec.frame_vars {
                dom.insert(
                    name.to_string(),
                    Iv::new(
                        interval::Bound::Fin(F::frac_of_f64(*lo)),
                        interval::Bound::Fin(F::frac_of_f64(*hi)),
                        false,
                    ),
                );
            }
            for (name, lo, hi) in spec.pixel_vars {
                dom.insert(
                    name.to_string(),
                    Iv::new(
                        interval::Bound::Fin(F::frac_of_f64(*lo)),
                        interval::Bound::Fin(F::frac_of_f64(*hi)),
                        false,
                    ),
                );
            }
            let stages = corpus::stage_map(spec.frame_vars, spec.pixel_vars);
            let sg = optimize(&p, &dom, &stages);
            let (pc, xc, kc) = sg.costs();
            assert!(
                kc <= p.cost(),
                "{} grew: {} -> {}",
                spec.name,
                p.cost(),
                kc
            );
            assert!((pc as u64) + (xc as u64) + (kc as u64) < 1_000_000u64, "{}", spec.name);
        }
    }

    /* ---- approx tier (TestApproxTier) ---- */

    #[test]
    fn fma_changes_bits() {
        let mut rng = rng::Mt19937::seed_int(3);
        let mut differs = 0;
        for _ in 0..1000 {
            let a = F::f32_round(rng.uniform(-10.0, 10.0));
            let b = F::f32_round(rng.uniform(-10.0, 10.0));
            let c = F::f32_round(rng.uniform(-10.0, 10.0));
            if !F::same_bits(F::add(F::mul(a, b), c), F::fma(a, b, c)) {
                differs += 1;
            }
        }
        assert!(differs > 100, "fma genuinely re-rounds ({} diffs)", differs);
    }

    #[test]
    fn approx_passes_report() {
        let p = parser::parse_program("ret x/2.0 + y*(y*0.5)").unwrap();
        let (p2, applied) = passes::approx_passes(&p);
        assert!(applied.iter().any(|a| a.contains("recip-mul")), "{:?}", applied);
        assert!(applied.iter().any(|a| a == "fma"), "{:?}", applied);
        // the rewritten program must still evaluate (the shape changed)
        let mut env = Env::new();
        env.insert("x".into(), 3.0);
        env.insert("y".into(), 4.5);
        let _ = eval::eval_program(&p2, &env);
    }

    /* ---- the gates ---- */

    /// gate 1 (reduced default; `soul omnimath gate1 --full` runs the
    /// canonical 4000-value experiment = Python's 9.27M exact evals)
    #[test]
    fn gate1_fast_equals_exact() {
        let n: usize = std::env::var("OMNIMATH_GATE1_VALUES")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(600);
        let (checked, mismatches) = gate1(n);
        assert_eq!(mismatches, 0, "checked {checked} op evaluations");
        assert!(checked > 10_000);
    }

    /// gate 2 (reduced default; `soul omnimath gate2 --full` runs the
    /// canonical 400 programs × 950 samples)
    #[test]
    fn gate2_random_programs_bit_exact() {
        let (n_prog, n_samples): (usize, usize) = match std::env::var("OMNIMATH_GATE2_FULL") {
            Ok(_) => (400, 800),
            _ => (80, 300),
        };
        let (mism, report) = gate2(n_prog, n_samples);
        assert_eq!(mism, 0, "{}", report);
    }

    /// the corpus verifier: every kernel, reduced counts (the full 34000-
    /// sample run is `soul omnimath demo`)
    #[test]
    fn corpus_verified_bit_exact() {
        let (rows, failures) = run_corpus(2000, 300, 40, 7).expect("corpus runs");
        assert_eq!(failures, 0, "kernel failures: {:?}", rows.iter().filter(|r| !r.ok()).map(|r| (r.name.clone(), r.n_mismatch, r.exact_mismatch)).collect::<Vec<_>>());
        // the flop ledger must MATCH the Python tool's measured report
        // (the port's optimizer produces the identical staged programs)
        let expect: &[(&str, u32, u32, u32, u32)] = &[
            ("reject", 14, 9, 5, 0),
            ("skip", 10, 4, 6, 0),
            ("glow", 26, 21, 5, 0),
            ("ellipsoid", 50, 38, 0, 9),
            ("cylinder", 45, 35, 0, 8),
            ("cone", 54, 40, 0, 11),
            ("paraboloid", 47, 37, 0, 8),
            ("hyperboloid", 54, 40, 0, 11),
            ("box", 36, 24, 0, 9),
            ("disc", 27, 26, 0, 1),
            ("capsule", 100, 63, 0, 18),
            ("quadform", 13, 0, 0, 11),
            ("smoothstep", 7, 0, 0, 7),
        ];
        for (name, before, kernel, pixel, prep) in expect {
            let r = rows.iter().find(|r| r.name == *name).unwrap_or_else(|| panic!("kernel {name} missing"));
            assert_eq!(r.before_cost, *before, "{} before", name);
            assert_eq!(r.kernel_cost, *kernel, "{} kernel after", name);
            assert_eq!(r.pixel_cost, *pixel, "{} pixel prelude", name);
            assert_eq!(r.prep_cost, *prep, "{} prep", name);
        }
    }

    /// gate 3: the emitted C99 is compiled and bit-compared (native only)
    #[test]
    #[cfg(not(target_arch = "wasm32"))]
    fn gate3_emitted_c99_bit_identical() {
        match gate3::run() {
            Ok(report) => {
                for l in &report.lines {
                    eprintln!("{}", l);
                }
                assert!(report.pass, "gate3: {:?}", report.lines);
            }
            Err(e) => {
                // no compiler present in a stripped environment: the gate
                // is skipped HONESTLY (the CLI reports the same)
                let no_cc = e.contains("no C compiler");
                assert!(no_cc, "gate3 error: {e}");
                eprintln!("gate3 SKIPPED: {e}");
            }
        }
    }
}

