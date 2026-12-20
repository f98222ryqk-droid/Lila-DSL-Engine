//! SOUL v2 — the CLI face of the omniopt-soul library.
//!
//! v2.35 — THIN: the module tree, the wasm polling plane, the job
//! parser and the human proof formatter live in src/lib.rs now (the
//! crate grew a second consumer — the wasm web demo). This file keeps
//! the CLI surface exactly as v2.34 shipped it: same subcommands
//! (selftest / synergy / genesis / lift-debug / check / the default
//! --job run), same flags, same exit codes.

use omniopt_soul::job::{self, BlockInput, Job, LearnedRule, Node, RootInput};
use omniopt_soul::{engine, json, oracle, parse_job, human_proof};
use omniopt_soul::{axioms, cegis, clean_synth, genesis, lift, synergy, vdpterm, divergence, eggcore};
use omniopt_soul::{affine, bits, divrem, enumerate, induce, proof, spec_extract, stochastic, wasmtime};
use omniopt_soul::read_input;
use omniopt_soul::write_output;
use std::rc::Rc;
use std::io::Read;
fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(String::as_str) == Some("selftest") {
        std::process::exit(selftest());
    }
    if args.first().map(String::as_str) == Some("synergy") {
        std::process::exit(synergy_cli(&args[1..]));
    }
    // v2.39 — OmniMath: the strict-IEEE-f32 source-to-source optimizer
    // (the omnimath-v1 tool ported to Rust; gates 1-3 are its proof)
    if args.first().map(String::as_str) == Some("omnimath") {
        std::process::exit(omnimath_cli(&args[1..]));
    }
    // v2.40 — the spec front door: a SemanticSpec JSON document (what a
    // tiny untrusted model would emit) in, a synthesized + example-
    // verified program out. The boundary is strict: malformed or
    // contradictory specs die HERE, zero synthesis cycles spent.
    if args.first().map(String::as_str) == Some("specsynth") {
        std::process::exit(specsynth_cli(&args[1..]));
    }
    // v2.50 — gfx-synth: the universal graphics lifting + three-tier
    // synthesis + the 4-stage zero-trust gate
    if args.first().map(String::as_str) == Some("gfx-synth") {
        // v2.62 — `soul gfx-synth analyze ...` (the Poly-STOKE
        // routing advisor) is its own sub-face
        if args.get(1).map(String::as_str) == Some("analyze") {
            std::process::exit(omniopt_soul::gfxsynth::cli_analyze(&args[2..]));
        }
        std::process::exit(omniopt_soul::gfxsynth::cli(&args[1..]));
    }
    // v2.30 — the Genesis universal-state synthesizer: builds the
    // (Regs, Mem, Trace) showcase circuits and runs the universal loop
    // on them, printing the MDL fitness ledger
    if args.first().map(String::as_str) == Some("genesis") {
        std::process::exit(genesis_cli());
    }
    // v2.31 — the lift plane's layer-by-layer debug showcase
    if args.first().map(String::as_str) == Some("lift-debug2") {
        std::process::exit(lift_debug2_cli());
    }
    if args.first().map(String::as_str) == Some("lift-debug") {
        std::process::exit(lift_debug_cli());
    }
    if args.first().map(String::as_str) == Some("check") {
        std::process::exit(check_cli(&args[1..]));
    }
    let mut job_path: Option<String> = None;
    let mut out_path: Option<String> = None;
    let mut proof_path: Option<String> = None;
    let mut rules_path: Option<String> = None;
    let mut rules_out_path: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--job" => job_path = args.get(i + 1).cloned(),
            "--out" => out_path = args.get(i + 1).cloned(),
            "--proof" => proof_path = args.get(i + 1).cloned(),
            "--rules" => rules_path = args.get(i + 1).cloned(),
            "--rules-out" => rules_out_path = args.get(i + 1).cloned(),
            // v2.27 — ALIEN MODE (Phase 3): seed-from-zero + the
            // cross-domain intrinsics grammar + the deep ridge window, and
            // the clean-slate synthesis tier runs on every detached spec
            "--mode" => {
                if args.get(i + 1).map(String::as_str) == Some("alien") {
                    engine::set_alien_mode(true);
                    i += 1;
                } else {
                    eprintln!("soul: --mode accepts only \"alien\"");
                    std::process::exit(1);
                }
            }
            // v2.27 — clean-slate synthesis without the full alien package
            "--clean-synth" => {
                engine::set_clean_synth(true);
                i -= 1; // a flagless option: do not skip the next arg
            }
            other => {
                eprintln!("soul: unknown argument {:?}", other);
                eprintln!("usage: soul --job <path|-> --out <path|-> [--proof <path>] [--rules <in>] [--rules-out <out>] [--mode alien] [--clean-synth]");
                std::process::exit(1);
            }
        }
        i += 2;
    }
    let (job_path, out_path) = match (job_path, out_path) {
        (Some(j), Some(o)) => (j, o),
        _ => {
            eprintln!("usage: soul --job <path|-> --out <path|-> [--proof <path>] [--rules <in>] [--rules-out <out>]");
            std::process::exit(1);
        }
    };

    let text = match read_input(&job_path) {
        Ok(t) => t,
        Err(e) => {
            eprintln!("soul: {}", e);
            std::process::exit(1);
        }
    };
    let mut job: Job = match parse_job(&text) {
        Ok(j) => j,
        Err(e) => {
            eprintln!("soul: job JSON rejected: {}", e);
            std::process::exit(1);
        }
    };
    // pre-seeded learned rules (the Phase 3 feedback loop) — best-effort,
    // the same tolerance as every version before: a malformed library
    // never fails the job, but now the stderr note names the culprit
    if let Some(rp) = &rules_path {
        match read_input(rp) {
            Ok(t) => match job::rules_from_json(&t) {
                Ok(extra) => job.rules.extend(extra),
                Err(e) => {
                    eprintln!("soul: --rules malformed, continuing without: {}", e);
                }
            },
            Err(e) => {
                eprintln!("soul: --rules file unreadable, continuing without: {}", e);
            }
        }
    }
    let out = engine::run_job(&job);
    if let Some(rop) = &rules_out_path {
        let _ = write_output(rop, &json::to_string_pretty(&out.learned));
    }
    let json_text = json::to_string_pretty(&out);
    if let Err(e) = write_output(&out_path, &json_text) {
        eprintln!("soul: {}", e);
        std::process::exit(1);
    }
    if let Some(p) = proof_path {
        let _ = write_output(&p, &human_proof(&out));
    }
    std::process::exit(match out.status.as_str() {
        "rewritten" => 0,
        "unchanged" => 3,
        "yield" => 4,
        _ => 1,
    });
}

/* ------------------------------------------------------------------ */
/* the Rule Synergy Fuzzer — offline playground CLI                    */
/* ------------------------------------------------------------------ */

/// soul synergy [--rules <path|->] [--out <path|->] [--seeds N]
///   exit 0 = ≥1 compound reified · 3 = no synergy found · 1 = error
/// The --out file ALWAYS carries the merged library (seed + compounds,
/// capped) so the caller can persist the permanent matrix either way.
fn synergy_cli(args: &[String]) -> i32 {
    let mut rules_path: Option<String> = None;
    let mut out_path: Option<String> = None;
    let mut seeds: u32 = 96;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--rules" => rules_path = args.get(i + 1).cloned(),
            "--out" => out_path = args.get(i + 1).cloned(),
            "--seeds" => {
                seeds = args
                    .get(i + 1)
                    .and_then(|s| s.parse::<u32>().ok())
                    .unwrap_or(96)
                    .clamp(4, 4096);
            }
            other => {
                eprintln!("soul synergy: unknown argument {:?}", other);
                eprintln!("usage: soul synergy [--rules <path|->] [--out <path|->] [--seeds N]");
                return 1;
            }
        }
        i += 2;
    }
    let mut library: Vec<LearnedRule> = Vec::new();
    if let Some(rp) = &rules_path {
        match read_input(rp) {
            Ok(t) => match job::rules_from_json(&t) {
                Ok(rules) => library = rules,
                Err(e) => {
                    eprintln!(
                        "soul synergy: --rules malformed, continuing with the base rulesets only: {}",
                        e
                    );
                }
            },
            Err(_) => {
                eprintln!("soul synergy: --rules unreadable or malformed — continuing with the base rulesets only");
            }
        }
    }
    let report = synergy::run_playground(&library, seeds);
    let merged = synergy::merge_with_library(&library, &report, 64);
    println!(
        "soul synergy: {} seed(s) · {} composition(s) probed · {} synergy(ies) found · {} compound(s) reified",
        report.seeds,
        report.compositions_tried,
        report.synergies_found,
        report.compounds.len()
    );
    for c in &report.compounds {
        println!(
            "  [{}] {} → {}  (origin {})",
            c.id,
            vdpterm::to_vdp(&c.lhs, c.width),
            vdpterm::to_vdp(&c.rhs, c.width),
            c.origin
        );
    }
    if let Some(op) = &out_path {
        if let Err(e) = write_output(op, &json::to_string_pretty(&merged)) {
            eprintln!("soul synergy: --out write failed: {}", e);
            return 1;
        }
    }
    if report.compounds.is_empty() {
        3
    } else {
        0
    }
}

/* ------------------------------------------------------------------ */
/* soul check — the job-plane pre-flight                               */
/* ------------------------------------------------------------------ */

/// soul check --job <path|-> [--rules <path>]
///   Parse + schema-validate WITHOUT running the engine — the job-runner's
///   pre-flight and the CI boundary check. The refusal carries the byte
///   offset and the key path. exit 0 = ok · 1 = rejected
fn check_cli(args: &[String]) -> i32 {
    let mut job_path: Option<String> = None;
    let mut rules_path: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--job" => job_path = args.get(i + 1).cloned(),
            "--rules" => rules_path = args.get(i + 1).cloned(),
            other => {
                eprintln!("soul check: unknown argument {:?}", other);
                eprintln!("usage: soul check --job <path|-> [--rules <path>]");
                return 1;
            }
        }
        i += 2;
    }
    let Some(jp) = job_path else {
        eprintln!("usage: soul check --job <path|-> [--rules <path>]");
        return 1;
    };
    let text = match read_input(&jp) {
        Ok(t) => t,
        Err(e) => {
            eprintln!("soul check: {}", e);
            return 1;
        }
    };
    let job = match parse_job(&text) {
        Ok(j) => j,
        Err(e) => {
            eprintln!("soul check: job JSON rejected: {}", e);
            return 1;
        }
    };
    let mut n_rules = job.rules.len();
    if let Some(rp) = &rules_path {
        match read_input(rp) {
            Ok(t) => match job::rules_from_json(&t) {
                Ok(extra) => n_rules += extra.len(),
                Err(e) => {
                    eprintln!("soul check: --rules rejected: {}", e);
                    return 1;
                }
            },
            Err(e) => {
                eprintln!("soul check: {}", e);
                return 1;
            }
        }
    }
    let n_roots: usize = job.blocks.iter().map(|b| b.roots.len()).sum();
    let n_hot = job.blocks.iter().filter(|b| b.hot).count();
    let n_region = job.blocks.iter().filter(|b| b.region).count();
    println!(
        "soul check: ok — {} block(s), {} root(s), {} hot, {} region(s), {} pre-seeded rule(s), budget {}ms",
        job.blocks.len(),
        n_roots,
        n_hot,
        n_region,
        n_rules,
        job.budget_ms
    );
    0
}

/* ------------------------------------------------------------------ */
/* v2.31 — lift debug CLI: one showcase through the layers, verbosely  */
/* ------------------------------------------------------------------ */

fn lift_debug_cli() -> i32 {
    use omniopt_soul::lift::{self, Pipeline, Stmt, load_slot};
    println!("== SOUL v2.31 lift-debug — the layer-by-layer showcase ==");
    let arg = |i: u32| omniopt_soul::job::Node::Arg { idx: i };
    let konst = |v: i64| omniopt_soul::job::Node::Const { v: v.to_string().into() };
    let bin = |op: &str, a: omniopt_soul::job::Node, b: omniopt_soul::job::Node| {
        omniopt_soul::job::bin_node(op, (a, b)).unwrap()
    };
    let icmp_eq = |a: omniopt_soul::job::Node, b: omniopt_soul::job::Node| omniopt_soul::job::Node::Icmp {
        pred: "eq".into(),
        kids: std::rc::Rc::new((a, b)),
    };
    let mut stmts = Vec::new();
    for i in 0..4u32 {
        stmts.push(Stmt::Store {
            buf: 0,
            idx: i,
            val: bin("and", bin("lshr", arg(0), konst(i as i64)), konst(1)),
        });
    }
    for i in 0..4u32 {
        stmts.push(Stmt::Filter {
            dst: 0x100 + i,
            cond: icmp_eq(arg(load_slot(0, i)), konst(1)),
            keep: arg(load_slot(0, i)),
        });
    }
    let mut acc = arg(0x100);
    for i in 1..4u32 {
        acc = bin("add", acc, arg(0x100 + i));
    }
    stmts.push(Stmt::Let { dst: 0x200, val: acc });
    let p = Pipeline { name: "filter-sum".into(), n_args: 2, elem_bits: 1, stmts, outs: vec![0x200] };

    let mut rng = omniopt_soul::oracle::SplitMix64(0x31EE_5117);
    let spec = lift::extract_spec(&p, &mut rng);
    println!("  spec: stores={:?} escapes={:?} class={:?} influences={:?}", spec.stores, spec.escapes, spec.class, spec.influences);
    let low = lift::lower_pipeline(&p);
    match low {
        Some((c, ns)) => println!("  lower: atoms={} stores={} regs={} trace={}", c.arena.len(), ns, c.regs_out.len(), c.trace.len()),
        None => println!("  lower: REFUSED"),
    }
    let results = lift::run_pipelines(std::slice::from_ref(&p), 10_000);
    for r in &results {
        println!(
            "  result: fired={:?} declined={:?} verified={} before={:?} after={:?} interp={} circuit={}",
            r.fired, r.declined, r.verified, r.before, r.after, r.interp_checks, r.circuit_checks
        );
        // interp sanity: a couple of tuples
        for t in [[0u64, 0u64], [0b1011u64, 0u64], [u64::MAX, 7u64]] {
            let o = lift::interp_observables(&p, &t);
            let w = lift::interp_observables(&r.best, &t);
            println!("    tuple {:?}: orig={:?} best={:?}", t, o, w);
        }
    }

    // v2.32 — the genesis-strategy probe: the dead-overwrite showcase,
    // layer by layer (lower → axiom pass → projection), so a refusal is
    // observable at the exact layer that declined
    println!("== v2.32 genesis probe: dead-overwrite ==");
    let mut dstmts = Vec::new();
    dstmts.push(Stmt::Store { buf: 0, idx: 2, val: bin("add", arg(0), konst(3)) });
    dstmts.push(Stmt::Store { buf: 0, idx: 2, val: bin("add", arg(1), konst(5)) });
    dstmts.push(Stmt::Let { dst: 0x201, val: bin("xor", arg(load_slot(0, 2)), konst(1)) });
    let pd = Pipeline {
        name: "dead-overwrite".into(),
        n_args: 2,
        elem_bits: 8,
        stmts: dstmts,
        outs: vec![load_slot(0, 2), 0x201],
    };
    match lift::lower_pipeline(&pd) {
        Some((mut c, ns)) => {
            println!(
                "  lower: atoms={} stores={} mem_root={:?} trace={}",
                c.arena.len(),
                ns,
                c.mem_root.is_some(),
                c.trace.len()
            );
            // dump the MemStore/MemLoad atoms in arena order
            for (i, a) in c.arena.iter().enumerate() {
                match a {
                    omniopt_soul::genesis::Atom::MemStore { addr, .. } => {
                        println!("    [{}] MemStore addr={:?}", i, addr);
                    }
                    omniopt_soul::genesis::Atom::MemLoad { addr, .. } => {
                        println!("    [{}] MemLoad addr={:?}", i, addr);
                    }
                    _ => {}
                }
            }
            let fired = omniopt_soul::genesis::memory_axiom_pass(&mut c);
            let cryst = omniopt_soul::genesis::crystallize_abstractions(&mut c, 2);
            println!(
                "  axioms: fired={} cryst={} stores_after={} atoms_after={}",
                fired,
                cryst,
                omniopt_soul::genesis::count_stores(&c),
                c.arena.len()
            );
        }
        None => println!("  lower: REFUSED"),
    }
    let r2 = lift::run_pipelines(std::slice::from_ref(&pd), 10_000);
    for r in &r2 {
        println!(
            "  strategy: fired={:?} declined={:?} verified={} stores {}→{}",
            r.fired, r.declined, r.verified, r.before.stores, r.after.stores
        );
    }
    // direct genesis() call — separates the strategy body from the gates
    let mut rng3 = omniopt_soul::oracle::SplitMix64(0x3EED_5117);
    let spec3 = lift::extract_spec(&pd, &mut rng3);
    // step-level trace: lower, axiom pass, decode — every intermediate
    if let Some((mut c3, _)) = lift::lower_pipeline(&pd) {
        let sb = omniopt_soul::genesis::count_stores(&c3);
        let f3 = omniopt_soul::genesis::memory_axiom_pass(&mut c3);
        let sa = omniopt_soul::genesis::count_stores(&c3);
        println!(
            "  genesis-trace: stores {}→{} axiom_fires={}",
            sb, sa, f3
        );
        for (i, a) in c3.arena.iter().enumerate() {
            if let omniopt_soul::genesis::Atom::MemStore { addr, .. } = a {
                let dec: Vec<&omniopt_soul::genesis::Atom> =
                    addr.iter().map(|&w| &c3.arena[w as usize]).collect();
                println!("    surviving store [{}] addr_dec={:?}", i, dec);
            }
        }
    }
    match lift::genesis(&pd, &spec3) {
        Some((q, tag)) => {
            println!("  genesis(): FIRED tag={} stmts={}", tag, q.stmts.len());
        }
        None => println!("  genesis(): REFUSED (returned None before any gate)"),
    }
    0
}

/* ------------------------------------------------------------------ */
/* v2.30 — genesis CLI: the universal-state synthesizer demo           */
/* ------------------------------------------------------------------ */

fn genesis_cli() -> i32 {    println!("== SOUL v2.30 genesis — the universal state-transition synthesizer ==");
    let mut rng = omniopt_soul::oracle::SplitMix64(0xDEAD_BEEF_CAFE_BABE);

    // the memory showcase: dead store + pinned trace + fold candidate
    let mc = genesis::memory_showcase();
    let stores_before = genesis::count_stores(&mc);
    let spec = genesis::TransitionSpec {
        n_args: mc.n_args,
        width: mc.width,
        orig: mc,
    };
    let cfg = genesis::GenesisConfig::default();
    let res = genesis::synthesize_any_code(&spec, &cfg, &mut rng);
    let stores_after = genesis::count_stores(&res.best);
    println!(
        "  memory plane: atoms {}→{}, stores {}→{}, mem_axioms fired {}, cegis_cx {} (final battery failures: {})",
        spec.orig.arena.len(),
        res.best.arena.len(),
        stores_before,
        stores_after,
        res.memory_axiom_fires,
        res.cegis_counterexamples,
        res.final_battery_failures
    );
    println!(
        "  fitness: cycles {}→{}, MDL bits {}→{}",
        genesis::dynamic_cycles(&spec.orig),
        genesis::dynamic_cycles(&res.best),
        genesis::compressed_bits(&spec.orig),
        genesis::compressed_bits(&res.best)
    );

    // the regs showcase: crystallization collapses the self-dup gates
    let rc = genesis::regs_showcase();
    let rspec = genesis::TransitionSpec {
        n_args: rc.n_args,
        width: rc.width,
        orig: rc,
    };
    let rres = genesis::synthesize_any_code(&rspec, &cfg, &mut rng);
    println!(
        "  regs plane: atoms {}→{}, crystallized {}, final battery failures {}",
        rspec.orig.arena.len(),
        rres.best.arena.len(),
        rres.crystallized,
        rres.final_battery_failures
    );

    // the bridge showcase: the CEGIS tree, bit-blasted and verified
    // from the atom basis alone
    let tree = genesis::bridge_showcase_tree();
    let bc = match genesis::node_to_circuit(&tree, 64) {
        Some(c) => c,
        None => {
            println!("  bridge: FAILED to bit-blast");
            return 1;
        }
    };
    let bspec = genesis::TransitionSpec {
        n_args: bc.n_args,
        width: bc.width,
        orig: bc,
    };
    // spot-verify the bridge on the corner battery: the bit-blasted
    // circuit must match the main oracle's tree evaluation exactly
    let mut bridge_ok = true;
    for t in genesis::corner_tuples(bspec.n_args) {
        let gs = genesis::eval_circuit(&bspec.orig, &t).unwrap();
        let reg_out: u64 = gs
            .regs_bits(&bspec.orig)
            .expect("regs_bits");
        let mut env6 = [0u64; 6];
            for (k, v) in t.iter().take(6).enumerate() {
                env6[k] = *v;
            }
            let tree_out = omniopt_soul::oracle::eval(&tree, &env6, 64).unwrap_or(0);
        if reg_out != tree_out {
            bridge_ok = false;
            break;
        }
    }
    let bres = genesis::synthesize_any_code(&bspec, &cfg, &mut rng);
    println!(
        "  bridge plane: atoms {}→{}, corner-equiv {}, final battery failures {}",
        bspec.orig.arena.len(),
        bres.best.arena.len(),
        bridge_ok,
        bres.final_battery_failures
    );
    0
}

/* ------------------------------------------------------------------ */
/* selftest — every phase gate                                         */
/* ------------------------------------------------------------------ */

fn n_arg(i: u32) -> Node {
    Node::Arg { idx: i }
}
fn n_const(v: i64) -> Node {
    Node::Const { v: v.to_string().into() }
}
fn bin(op: &str, a: Node, b: Node) -> Node {
    axioms::make_bin(op, a, b).unwrap()
}

fn block(label: &str, hot: bool, roots: Vec<(&str, Node)>) -> BlockInput {
    BlockInput {
        function: "selftest".into(),
        label: label.into(),
        width: 64,
        hot,
        region: false,
        roots: roots
            .into_iter()
            .map(|(id, tree)| RootInput { id: id.into(), tree })
            .collect(),
    }
}

/// a REGION-labeled block from a named "module" — the v2.17 WPO gates
/// need blocks from different functions so the cascade's cross-block
/// firing is visible
fn region_block(module: &str, label: &str, hot: bool, roots: Vec<(&str, Node)>) -> BlockInput {
    BlockInput {
        function: module.into(),
        label: label.into(),
        width: 64,
        hot,
        region: true,
        roots: roots
            .into_iter()
            .map(|(id, tree)| RootInput { id: id.into(), tree })
            .collect(),
    }
}

fn find_root<'a>(out: &'a job::SoulOutput, label: &str) -> Option<&'a job::RootRewrite> {
    out.blocks.iter().find(|b| b.label == label).and_then(|b| b.roots.first())
}

/// deterministic pseudo-random tree generator (fuzz gate)
fn junk_tree(rng: &mut oracle::SplitMix64, depth: u32, args: u32) -> Node {
    let ops = ["add", "sub", "mul", "and", "or", "xor", "shl", "lshr", "ashr"];
    if depth == 0 || rng.next() % 5 == 0 {
        if rng.next() % 2 == 0 {
            return n_arg((rng.next() % args as u64) as u32);
        }
        return n_const((rng.next() % 7) as i64);
    }
    let op = ops[(rng.next() as usize) % ops.len()];
    let a = junk_tree(rng, depth - 1, args);
    // shifts must take a CONSTANT amount (non-const shifts are poison)
    let b = match op {
        "shl" | "lshr" | "ashr" => n_const((rng.next() % 63) as i64),
        _ => junk_tree(rng, depth - 1, args),
    };
    bin(op, a, b)
}

/// The CEGIS selftest showcase: xor((a0&1) ^ (a1&1), a2&0) — 5 nodes,
/// 3 args, semantically ≡ (a0^a1)&1 (2 nodes, cost10 55 → 22). No axiom
/// derives it (distribution of & over ^ is semantic, not in the library);
/// 3 args gate enumeration's n≥2 tiers off; the ladder prefers the
/// systematic tier on cost ties.
fn cegis_showcase() -> Node {
    Node::Xor {
        kids: Rc::new((
            bin("xor", bin("and", n_arg(0), n_const(1)), bin("and", n_arg(1), n_const(1))),
            bin("and", n_arg(2), n_const(0)),
        )),
    }
}

/// The ben-hash main:156 shape (v2.8's affine showcase): a 12-deep
/// unrolled CPython-style hash chain — mul×4, add×8, every mul by the
/// const 1000003, each arg exactly once. Affine over Z/2^64 with
/// coefficients arg0·M⁴ … arg5·1 + C₀; cost10 212, latency 20.
fn affine_showcase() -> Node {
    let m = || n_const(1_000_003);
    let h = bin("mul", n_arg(0), m());
    let h = bin("add", bin("add", h, n_const(11)), n_arg(1));
    let h = bin("mul", h, m());
    let h = bin("add", bin("add", h, n_const(11)), n_arg(3));
    let h = bin("mul", h, m());
    let h = bin("add", bin("add", h, n_const(11)), n_arg(4));
    let h = bin("mul", h, m());
    bin("add", bin("add", h, n_const(11)), n_arg(5))
}


/* ------------------------------------------------------------------ */
/* OmniMath CLI — demo / kernel / gates / optimize                     */
/* ------------------------------------------------------------------ */

fn omnimath_cli(args: &[String]) -> i32 {
    let sub = args.first().map(String::as_str).unwrap_or("");
    let mut flag = |name: &str, default: &str| -> String {
        match args.iter().position(|a| a == name) {
            Some(i) => args.get(i + 1).cloned().unwrap_or_else(|| default.to_string()),
            None => default.to_string(),
        }
    };
    let has = |name: &str| args.iter().any(|a| a == name);
    use omniopt_soul::omnimath as o;
    match sub {
        "demo" => {
            let n_random: usize = flag("--samples", "30000").parse().unwrap_or(30000);
            let n_corner: usize = flag("--corner", "4000").parse().unwrap_or(4000);
            let n_exact: usize = flag("--exact", "200").parse().unwrap_or(200);
            let seed: i64 = flag("--seed", "7").parse().unwrap_or(7);
            let report_path = {
                let i = args.iter().position(|a| a == "--report");
                i.map(|k| args[k + 1].clone())
            };
            println!("==============================================================================");
            println!("OmniMath (Rust) -- math into a cheaper format, same output (bit-exact)");
            println!("corpus: MOSAIC kernels reconstructed from the LILA v73 report");
            println!("==============================================================================");
            let (rows, failures) = match o::run_corpus(n_random, n_corner, n_exact, seed) {
                Ok(x) => x,
                Err(e) => {
                    eprintln!("soul omnimath: {}", e);
                    return 1;
                }
            };
            for r in &rows {
                println!("{}", o::demo_line(r));
                for ex in r.examples.iter().take(2) {
                    println!("   {}", ex);
                }
            }
            let total_before: u32 = rows.iter().map(|r| r.before_cost).sum();
            let total_kernel: u32 = rows.iter().map(|r| r.kernel_cost).sum();
            println!("------------------------------------------------------------------------------");
            println!(
                "TOTAL per-visit flops across the corpus: {} -> {} kernel (+ pixel preludes amortized)",
                total_before, total_kernel
            );
            println!(
                "verdict: {}/{} kernels bit-exact verified",
                rows.len() - failures,
                rows.len()
            );
            if let Some(path) = report_path {
                let md = o::report_md(&rows, n_random, n_corner, n_exact, seed);
                if let Err(e) = std::fs::write(&path, md + "\n") {
                    eprintln!("soul omnimath: report write failed: {}", e);
                    return 1;
                }
                println!("report written: {}", path);
            }
            if has("--approx") {
                let (applied, bins, worst, hits) = o::tier_b_demo(seed);
                println!("------------------------------------------------------------------------------");
                println!(
                    "TIER B (contract-breaking, NOT applied by default): {:?} ...",
                    applied.iter().take(4).cloned().collect::<Vec<_>>()
                );
                let top: Vec<String> = bins
                    .iter()
                    .map(|(d, c)| format!("{}ulp={}", d, c))
                    .collect();
                println!(
                    "  ULP histogram over 200000 rays ({} hits, close camera; max {}): {}",
                    hits,
                    worst,
                    top.join(", ")
                );
            }
            match o::flagship_zig() {
                Ok(src) => {
                    println!("------------------------------------------------------------------------------");
                    println!("emitted Zig (strict-op contract, staged):");
                    println!("{}", src);
                }
                Err(e) => eprintln!("flagship emit failed: {}", e),
            }
            if failures == 0 {
                0
            } else {
                1
            }
        }
        "kernel" => {
            let name = match args.get(1) {
                Some(n) => n.clone(),
                None => {
                    eprintln!("usage: soul omnimath kernel <name> [--samples N] [--corner N] [--exact N] [--seed N]");
                    return 2;
                }
            };
            let spec = match o::kernel_by_name(&name) {
                Some(s) => s,
                None => {
                    eprintln!("soul omnimath: unknown kernel {:?} (try: reject skip glow ellipsoid cylinder cone paraboloid hyperboloid box disc capsule quadform smoothstep)", name);
                    return 2;
                }
            };
            let n_random: usize = flag("--samples", "30000").parse().unwrap_or(30000);
            let n_corner: usize = flag("--corner", "4000").parse().unwrap_or(4000);
            let n_exact: usize = flag("--exact", "200").parse().unwrap_or(200);
            let seed: i64 = flag("--seed", "7").parse().unwrap_or(7);
            match o::verify_kernel(&spec, n_random, n_corner, n_exact, seed) {
                Ok(v) => {
                    println!("{}", o::demo_line(&v.result));
                    println!("--- staged program ---");
                    println!("prep:");
                    println!("{}", v.result.prep_src);
                    println!("pixel:");
                    println!("{}", v.result.pixel_src);
                    println!("kernel:");
                    println!("{}", v.result.kernel_src);
                    if v.result.ok() {
                        0
                    } else {
                        1
                    }
                }
                Err(e) => {
                    eprintln!("soul omnimath: {}", e);
                    1
                }
            }
        }
        "gate1" => {
            let n: usize = flag("--values", "4000").parse().unwrap_or(4000);
            let (checked, mismatches) = o::gate1(n);
            println!("checked {} op evaluations, mismatches={}", checked, mismatches);
            if mismatches == 0 {
                println!("GATE 1 PASS: fast path is bit-identical to exact rational path");
                0
            } else {
                println!("GATE 1 FAIL");
                1
            }
        }
        "gate2" => {
            let n_prog: usize = flag("--programs", "400").parse().unwrap_or(400);
            let n_samples: usize = flag("--samples", "800").parse().unwrap_or(800);
            let (mism, report) = o::gate2(n_prog, n_samples);
            println!(
                "gate2: {} random programs x {}+150 samples, mismatches={}",
                n_prog, n_samples, mism
            );
            if !report.is_empty() {
                eprintln!("{}", report);
            }
            if mism == 0 {
                println!("GATE 2 PASS");
                0
            } else {
                println!("GATE 2 FAIL");
                1
            }
        }
        "gate3" => {
            match o::gate3::run() {
                Ok(report) => {
                    for l in &report.lines {
                        println!("{}", l);
                    }
                    if report.pass {
                        println!("GATE 3 PASS (emitted C99 compiled by cc, bit-compared over {} rays/kernel)", o::gate3::N);
                        0
                    } else {
                        println!("GATE 3 FAIL");
                        1
                    }
                }
                Err(e) => {
                    eprintln!("gate3: {}", e);
                    1
                }
            }
        }
        "optimize" => {
            let path = match args.get(1) {
                Some(p) => p.clone(),
                None => {
                    eprintln!("usage: soul omnimath optimize <file.omni> [--lang zig|glsl|c]");
                    return 2;
                }
            };
            let lang = flag("--lang", "zig");
            let src = match std::fs::read_to_string(&path) {
                Ok(t) => t,
                Err(e) => {
                    eprintln!("soul omnimath: {}: {}", path, e);
                    return 1;
                }
            };
            match o::parser::parse_program(&src) {
                Ok(p) => {
                    let empty_dom = std::collections::HashMap::new();
                    let empty_stages = std::collections::HashMap::new();
                    let sg = o::optimize(&p, &empty_dom, &empty_stages);
                    let mut lets = sg.prep.clone();
                    lets.extend(sg.pixel.iter().cloned());
                    lets.extend(sg.kernel.iter().cloned());
                    println!(
                        "{}",
                        o::program_str(&o::Program { lets, ret: sg.ret.clone() }, "    ")
                    );
                    0
                }
                Err(e) => {
                    eprintln!("soul omnimath: parse error: {}", e);
                    1
                }
            }
        }
        _ => {
            eprintln!("usage: soul omnimath <demo|kernel|gate1|gate2|gate3|optimize> [args]");
            eprintln!("  demo [--samples N] [--corner N] [--exact N] [--seed N] [--report PATH] [--approx]");
            eprintln!("  kernel <name> [--samples N] [--corner N] [--exact N] [--seed N]");
            eprintln!("  gate1 [--values N] / gate2 [--programs N] [--samples N] / gate3");
            eprintln!("  optimize <file.omni> [--lang zig|glsl|c]");
            2
        }
    }
}


/* ------------------------------------------------------------------ */
/* specsynth CLI — the from-scratch front door                          */
/* ------------------------------------------------------------------ */

/// `soul specsynth <spec.json|-> [--out PATH]`
///
/// Reads a SemanticSpec document (the strict JSON a tiny untrusted
/// front-end model is ALLOWED to emit — nothing else), runs the full
/// non-neural engine on the seeded spec, and reports:
///   * ACCEPTED  — the synthesized tree, its latency, the example
///                 verification verdict (the oracle's evaluator judges
///                 every example) and the constraint checks
///   * AMBIGUOUS — the document asked a question; it is surfaced
///                 verbatim and NOTHING is synthesized
///   * REJECTED  — the boundary refused the document; the error carries
///                 the exact field path that offended
fn specsynth_cli(args: &[String]) -> i32 {
    use omniopt_soul::specfront::{self, FrontOutcome};
    let path = match args.first() {
        Some(p) => p.clone(),
        None => {
            eprintln!("usage: soul specsynth <spec.json|-> [--out PATH]");
            eprintln!("  the spec document: OMNIJSON strict schema (name/desc/inputs/width/");
            eprintln!("  constraints/examples/budgetMs), or {{\"status\": \"ambiguous\", \"question\": \"…\"}}");
            return 2;
        }
    };
    let out_path = {
        let i = args.iter().position(|a| a == "--out");
        i.map(|k| args[k + 1].clone())
    };
    // v2.41 — --probe: run the leave-one-out consistency probe and
    // report a LOCALIZED contradiction (which example, what it claims,
    // what the rest imply). The probe is EVIDENCE, not a verdict: the
    // tier's search can miss the true tree on a 5-example subset of a
    // sparse-but-consistent spec, which would fake an outlier. Default
    // off — silence beats a false accusation; the flag makes the
    // interrogation explicit.
    let run_probe = args.iter().any(|a| a == "--probe");
    let text = match read_input(&path) {
        Ok(t) => t,
        Err(e) => {
            eprintln!("soul specsynth: {}", e);
            return 1;
        }
    };
    match specfront::spec_from_text(&text) {
        FrontOutcome::Ambiguous { question } => {
            println!("AMBIGUOUS — the spec asks a question instead of specifying:");
            println!("  {}", question);
            println!("\nsynthesis skipped (zero cycles spent); answer the question");
            println!("and resubmit the document.");
            3
        }
        FrontOutcome::Rejected { err } => {
            eprintln!("REJECTED at the boundary — the document never reached the engine:");
            eprintln!("  {}", err);
            1
        }
        FrontOutcome::Accepted { spec, job, examples_checked } => {
            let out = engine::run_job(&job);
            println!("ACCEPTED — spec \"{}\" ({})", spec.name, spec.desc);
            // v2.41 — --probe: the leave-one-out consistency interrogation.
            // Runs ONLY under the flag: a misprediction by a 5-example
            // re-synthesis is evidence of an outlier, not proof — the
            // search may just have missed the true tree on the subset.
            if run_probe {
                match specfront::loo_probe(&spec) {
                    Some((idx, claimed, implied)) => {
                        println!(
                            "  CONSISTENCY: example {} CONTRADICTS the others — it claims {} but the rest imply {}",
                            idx + 1, claimed, implied
                        );
                        println!("    the examples are pairwise-consistent, but removing example {} lets the tier", idx + 1);
                        println!("    find compact arithmetic that disagrees with it. Interrogate the source");
                        println!("    of example {} — one of the two values is wrong.", idx + 1);
                    }
                    None => {
                        println!("  CONSISTENCY: no localized contradiction (every holdout predicted)");
                    }
                }
            }
            println!(
                "  inputs: {}  width: {}  examples: {} (all decoded + pairwise-consistent)",
                spec.inputs.len(),
                spec.width,
                spec.examples.len()
            );
            if !spec.constraints.is_empty() {
                println!("  constraints: {}", spec.constraints.len());
            }
            for b in &out.blocks {
                for r in &b.roots {
                    println!("\n  root \"{}\":", r.id);
                    println!("    seed (the spec's intent, lifted):  {}", r.before);
                    println!("    synthesized:                        {}", r.after);
                    println!(
                        "    latency: {} -> {}",
                        r.before_latency, r.after_latency
                    );
                    // THE judge: the oracle's own evaluator on every example
                    let (checked, ok) = specfront::verify_examples(&r.tree, &spec);
                    let cons_ok = specfront::verify_constraints(&r.tree, &spec);
                    if ok && cons_ok {
                        println!(
                            "    examples: {}/{} VERIFIED (oracle-evaluated, bit-exact)",
                            checked, examples_checked
                        );
                        println!("    constraints: PASS");
                        println!("    status: SYNTHESIZED + VERIFIED");
                    } else {
                        println!(
                            "    examples: {}/{} FAILED (candidate rejected)",
                            checked, examples_checked
                        );
                        if !cons_ok {
                            println!("    constraints: FAILED");
                        }
                        println!("    status: FAILED VERIFICATION (report this — a bug)");
                    }
                }
            }
            println!("\n  engine status: {}", out.status);
            if let Some(op) = &out_path {
                let json_text = json::to_string_pretty(&out);
                if let Err(e) = write_output(op, &json_text) {
                    eprintln!("soul specsynth: {}", e);
                    return 1;
                }
                println!("  engine output written: {}", op);
            }
            0
        }
    }
}

fn selftest() -> i32 {
    let mut failures: Vec<String> = Vec::new();
    let say = |ok: bool, what: &str| {
        println!("  {} {}", if ok { "ok" } else { "FAIL" }, what);
    };
    let check = |ok: bool, what: &str, failures: &mut Vec<String>| {
        say(ok, what);
        if !ok {
            failures.push(what.to_string());
        }
    };

    println!("== SOUL v2 selftest — the hybrid superoptimizer ==");

    // ---------------- Tier-1 axiom showcases (v1 carried) ----------------
    let job1 = Job {
        version: 1,
        budget_ms: 40,
        rules: vec![],
        blocks: vec![
            block("mul2", false, vec![("%m2", bin("mul", n_arg(0), n_const(2)))]),
            block("mul3", false, vec![("%m3", bin("mul", n_arg(0), n_const(3)))]),
            block(
                "abs",
                false,
                vec![(
                    "%abs",
                    Node::Sel {
                        kids: Rc::new((
                            Node::Icmp { pred: "slt".into(), kids: Rc::new((n_arg(0), n_const(0))) },
                            bin("sub", n_const(0), n_arg(0)),
                            n_arg(0),
                        )),
                    },
                )],
            ),
            block("comm", false, vec![("%comm", bin("add", n_arg(0), n_arg(1)))]),
        ],
        pipelines: vec![],
    };
    let out1 = engine::run_job(&job1);

    let r = find_root(&out1, "mul2");
    check(
        r.map(|r| r.after.starts_with("(shl64") && r.before_latency == 3 && r.after_latency == 1 && r.proof.len() == 1 && r.proof[0].axiom == "mul-pow2" && r.proof_kind == "chain")
            .unwrap_or(false),
        "axiom: mul-pow2 (mul x 2) → (shl x 1), latency 3→1, 1-step chain",
        &mut failures,
    );
    let r = find_root(&out1, "mul3");
    check(
        r.map(|r| r.after.starts_with("(add64 (shl64") && r.after_latency < r.before_latency && r.proof.iter().any(|p| p.axiom == "add-shl-mul"))
            .unwrap_or(false),
        "axiom: add-shl-mul (mul x 3) → (add (shl x 1) x)",
        &mut failures,
    );
    let r = find_root(&out1, "abs");
    check(
        r.map(|r| r.after.starts_with("(sub64 (xor64") && r.after.contains("ashr64") && r.before_latency == 4 && r.after_latency == 3 && r.proof.iter().any(|p| p.axiom == "abs-branchless"))
            .unwrap_or(false),
        "axiom: abs-branchless |x| select → (x^mask)-mask, 4→3",
        &mut failures,
    );
    check(
        find_root(&out1, "comm").is_none(),
        "honesty gate: comm-only block reports no rewrite",
        &mut failures,
    );

    // ---------------- Phase 1 gate: generic axioms, no hand rules --------
    // cancel-xor: (x^5)^5 → x — v1 had no rule for this; the generic
    // cancellation axiom derives it with a 1-step chain.
    let job2 = Job {
        version: 1,
        budget_ms: 40,
        rules: vec![],
        blocks: vec![
            block("cancelxor", false, vec![("%cx", bin("xor", bin("xor", n_arg(0), n_const(5)), n_const(5)))]),
            // factoring: x*3 + x*5 → x*(3+5) → x*8 → x<<3 — needs assoc +
            // factor-mul + const-fold + mul-pow2 all in one chain
            block(
                "factor",
                false,
                vec![("%f", bin("add", bin("mul", n_arg(0), n_const(3)), bin("mul", n_arg(0), n_const(5))))],
            ),
        ],
        pipelines: vec![],
    };
    let out2 = engine::run_job(&job2);
    let r = find_root(&out2, "cancelxor");
    check(
        r.map(|r| r.after == "(a0/w64)" && r.proof.len() == 1 && r.proof[0].axiom == "cancel-xor" && r.proof_kind == "chain")
            .unwrap_or(false),
        "phase1: cancel-xor (x^5)^5 → x, 1-step chain (generic axiom)",
        &mut failures,
    );
    let r = find_root(&out2, "factor");
    check(
        r.map(|r| r.after.starts_with("(shl64") && engine::oracle_equiv(&job2.blocks[1].roots[0].tree, &r.tree, 64) && r.proof_kind == "chain")
            .unwrap_or(false),
        "phase1: factor+fold mul(x,3)+mul(x,5) → shl(x,3), chain proof",
        &mut failures,
    );

    // ---------------- Phase 4 + witness: enumeration --------------------
    // x - (x&1) ≡ x & ~1 — no axiom derives it; the enumeration tier finds
    // the 1-op form, the oracle proves it on 64 tuples, the engine emits a
    // WITNESS (not a chain), and induction extracts the general rule.
    let enum_tree = bin("sub", n_arg(0), bin("and", n_arg(0), n_const(1)));
    let job3 = Job {
        version: 1,
        budget_ms: 60,
        rules: vec![],
        blocks: vec![block("enumwin", false, vec![("%ew", enum_tree.clone())])],
        pipelines: vec![],
    };
    let out3 = engine::run_job(&job3);
    let r = find_root(&out3, "enumwin");
    let enum_ok = r
        .map(|r| {
            r.after_latency == 1
                && r.after.starts_with("(and64 (a0/w64) (c64:18446744073709551614)")
                // v2.17: the pass-3 reification upgrades the enumeration
                // discovery from a witness certificate to a full CHAIN
                // citing the freshly induced rule — same run
                && r.proof_kind == "chain"
                && r.proof.iter().any(|p| p.axiom.starts_with("learned:"))
                && engine::oracle_equiv(&enum_tree, &r.tree, 64)
        })
        .unwrap_or(false);
    check(
        enum_ok,
        "phase4: enumeration finds (and x ~1) for x-(x&1) — and the cascade reifies it in-run (witness → learned-chain)",
        &mut failures,
    );
    check(
        out3.stats.tier_wins.enumerate >= 1,
        "phase4: tier accounting credits the enumeration win",
        &mut failures,
    );
    // the induced rule exists, is general (variable), and validates
    let induced: Vec<LearnedRule> = out3.learned.clone();
    check(
        induced
            .iter()
            .any(|lr| vdpterm::to_vdp(&lr.lhs, 64).contains("(sub64") && vdpterm::to_vdp(&lr.rhs, 64).contains("(and64")),
            "phase3: diff-to-rule induced sub(a0, and(a0, 1)) → and(a0, ~1)",
            &mut failures,
        );

    // ---------------- Phase 3 gate: the learning loop -------------------
    // Round 2: a DIFFERENT block containing the same shape fires the
    // learned rule inside the SATURATION and earns a full CHAIN proof
    // (learned:<id> step) — the machine-discovered rule became an axiom.
    let round2_tree = bin("mul", bin("sub", n_arg(0), bin("and", n_arg(0), n_const(1))), n_const(9));
    let job4 = Job {
        version: 1,
        budget_ms: 60,
        rules: induced.clone(),
        blocks: vec![block("round2", false, vec![("%r2", round2_tree.clone())])],
        pipelines: vec![],
    };
    let out4 = engine::run_job(&job4);
    let r = find_root(&out4, "round2");
    check(
        r.map(|r| {
            r.proof_kind == "chain"
                && r.proof.iter().any(|p| p.axiom.starts_with("learned:"))
                && engine::oracle_equiv(&round2_tree, &r.tree, 64)
                && r.after_latency < r.before_latency
        })
        .unwrap_or(false),
        "phase3: learned rule fires on a NEW block with a chain proof (learning loop closed)",
        &mut failures,
    );

    // ---------------- Phase 2 gate: stochastic search --------------------
    // 24 deterministic junk trees (5 args → enumeration skipped, shapes
    // beyond the axioms): every accepted result must be oracle-equivalent,
    // Pareto-better, and bit-identical across two runs (determinism).
    let mut rng = oracle::SplitMix64(0xDEADBEEFCAFEBABE);
    let mut blocks5: Vec<BlockInput> = Vec::new();
    for k in 0..24u64 {
        let t = junk_tree(&mut rng, 3, 5);
        blocks5.push(block(&format!("junk{}", k), true, vec![("%j", t)]));
    }
    let mut blocks5b: Vec<BlockInput> = Vec::new();
    let mut rng = oracle::SplitMix64(0xDEADBEEFCAFEBABE);
    for k in 0..24u64 {
        let t = junk_tree(&mut rng, 3, 5);
        blocks5b.push(block(&format!("junk{}", k), true, vec![("%j", t)]));
    }
    let job5 = Job {
        version: 1,
        // 100ms — OFF THE SATURATION BOUNDARY, deliberately: the
        // determinism contract this gate proves ("same inputs →
        // bit-identical outputs") holds exactly where the wall-clock
        // safety valve does NOT change its mind run-to-run. The junk
        // saturations are bimodal — completable blocks finish in ≤1ms,
        // the pathological one (junk2) needs ≥23s inside a SINGLE
        // egglog step — so any budget in [10ms, 800ms] is two orders
        // of magnitude from both modes and cannot flicker a
        // completable block between yield and no-yield (the v2.8 round
        // caught exactly that flake at budget 40, 1-in-61, with a
        // layout-dependent marginal block; 100ms sits mid-gap on the
        // log scale). The valve itself stays covered by the real-job
        // yield protocol (ben-hash exits 4 — WORKLOG v2.5).
        budget_ms: 100,
        rules: vec![],
        blocks: blocks5b,
        pipelines: vec![],
    };
    let out5 = engine::run_job(&job5);
    let out5b = engine::run_job(&job5);
    let mut safe = true;
    let mut improved = 0u32;
    for (i, b) in out5.blocks.iter().enumerate() {
        for r in &b.roots {
            if !engine::oracle_equiv(&blocks5[i].roots[0].tree, &r.tree, 64) {
                safe = false;
            }
            if !(omniopt_soul::latency::pareto_improves(&r.tree, &blocks5[i].roots[0].tree)) {
                safe = false;
            }
            improved += 1;
        }
    }
    check(safe, "phase2: stochastic results are oracle-equivalent + Pareto (never wrong)", &mut failures);
    {
        // diff-diagnostics on mismatch: WHICH block/root/field moved —
        // a bare boolean hides the culprit (the v2.8 flake hunt needed
        // this; one-in-60 failures print their own evidence now)
        let a = json::to_string(&out5.blocks);
        let b = json::to_string(&out5b.blocks);
        let ok = a == b;
        if !ok {
            eprintln!("[determinism-diff] run1 len {} run2 len {}", a.len(), b.len());
            for (i, (x, y)) in out5.blocks.iter().zip(out5b.blocks.iter()).enumerate() {
                let sx = json::to_string(x);
                let sy = json::to_string(y);
                if sx != sy {
                    eprintln!("[determinism-diff] block {} ({}) differs", i, x.label);
                    eprintln!("  run1 note: {:?}", x.note);
                    eprintln!("  run2 note: {:?}", y.note);
                    for (rx, ry) in x.roots.iter().zip(y.roots.iter()) {
                        if json::to_string(rx) != json::to_string(ry) {
                            eprintln!("  root {} run1 kind={} lat {}/{} run2 kind={} lat {}/{}",
                                rx.id, rx.proof_kind, rx.before_latency, rx.after_latency,
                                ry.proof_kind, ry.before_latency, ry.after_latency);
                        }
                    }
                    break;
                }
            }
        }
        check(ok, "phase2: bit-identical across two runs (determinism contract)", &mut failures);
    }
    check(
        improved >= 3,
        &format!("phase2: stochastic/search productive on junk trees ({} rewrites)", improved),
        &mut failures,
    );

    // ---------------- Phase 2b gate: CEGIS ------------------------------
    // A deterministic showcase the axioms cannot derive (distribution of
    // & over ^ is semantic — not in the axiom library), the enumeration
    // tier cannot reach (3 args gate its n≥2 tiers off), and the random
    // walk cannot beat on cost ties (the ladder prefers the systematic
    // tier). CEGIS must find and witness it:
    //   xor((a0&1) ^ (a1&1), a2&0) ≡ (a0^a1)&1 ≡ (a0+a1)&1
    // (5 nodes / latency 5 → 2 nodes / latency 2, cost10 55 → 22. The
    //  generator's deterministic pick is the add-form: bit 0 of a sum is
    //  the xor of the bit 0s — carries move upward, bit 0 never sees them.)
    let cegis_tree = cegis_showcase();
    let job_cw = Job {
        version: 1,
        budget_ms: 60,
        rules: vec![],
        blocks: vec![block("cegiswin", false, vec![("%cw", cegis_tree.clone())])],
        pipelines: vec![],
    };
    let out_cw = engine::run_job(&job_cw);
    let r = find_root(&out_cw, "cegiswin");
    check(
        r.map(|r| {
            // the showcase tree is 11 nodes — past the induction size cap
            // (≤8) — so NO rule is reified from it and the witness path
            // stays exercised (the cascade never touches it)
            r.proof_kind == "witness"
                && r.after_latency == 2
                && r.before_latency == 5
                && r.after.starts_with("(and64")
                && engine::oracle_equiv(&cegis_tree, &r.tree, 64)
                && omniopt_soul::latency::cost10(&r.tree) < omniopt_soul::latency::cost10(&cegis_tree)
        })
        .unwrap_or(false),
        "phase2b: cegis finds the 2-node (a0+a1)&1 form for the 5-node 3-arg showcase, witness certificate",
        &mut failures,
    );
    check(
        out_cw.stats.tier_wins.cegis >= 1,
        "phase2b: the ladder credits the systematic tier (cegis) over the random walk on ties",
        &mut failures,
    );
    // the counterexample feedback mechanism, exercised directly: a
    // divergent candidate is rejected by verify() and its tuple joins E
    {
        let spec = bin("add", n_arg(0), n_const(1));
        let near = bin("add", n_arg(0), n_const(2));
        let (grew, accepted) = cegis::probe_feedback(&spec, &near, 64);
        check(
            grew && !accepted,
            "phase2b: counterexample feedback — the divergent tuple joined E and the candidate died",
            &mut failures,
        );
    }

    // ---------------- Phase 1c gate: linear-form synthesis (v2.8) ------
    // The ben-hash main:156 shape — a 12-deep unrolled CPython-style
    // hash chain that clang -O2 AND -O3 leave untouched (verified on
    // LLVM 19), no axiom can re-associate, no 3-deep grammar can rebuild,
    // and the random walk cannot cross. The affine tier must read the
    // coefficients off by evaluation, flatten to
    //   arg0·M⁴ + arg1·M³ + arg3·M² + arg4·M + arg5 + C₀
    // (4 muls + 5 adds: cost10 212 → 179, latency 20 → 17) and the
    // ladder must accept it with a witness certificate.
    let affine_tree = affine_showcase();
    {
        let (tried, accepted) = affine::probe_affine(&affine_tree, 64);
        check(
            tried && accepted,
            "phase1c: affine probe flattens the hash chain (gate + closed-form synthesis)",
            &mut failures,
        );
        let (tried2, accepted2) = affine::probe_affine(&bin("xor", n_arg(0), n_arg(1)), 64);
        check(
            !tried2 && !accepted2,
            "phase1c: xor is outside {add,sub,mul} — honest gate rejection",
            &mut failures,
        );
        let (tried3, accepted3) = affine::probe_affine(&bin("mul", n_arg(0), n_arg(1)), 64);
        check(
            !tried3 && !accepted3,
            "phase1c: mul of two non-consts is not affine — honest gate rejection",
            &mut failures,
        );
    }
    let job_aff = Job {
        version: 1,
        budget_ms: 60,
        rules: vec![],
        blocks: vec![block("affwin", false, vec![("%aw", affine_tree.clone())])],
        pipelines: vec![],
    };
    let out_aff = engine::run_job(&job_aff);
    let r_aff = find_root(&out_aff, "affwin");
    check(
        r_aff
            .map(|r| {
                r.proof_kind == "witness"
                    && r.before_latency == 20
                    && r.after_latency == 17
                    && omniopt_soul::latency::cost10(&r.tree) == 179
                    && engine::oracle_equiv(&affine_tree, &r.tree, 64)
            })
            .unwrap_or(false),
        "phase1c: the ladder accepts the flattened form (cost10 212→179, lat 20→17, witness)",
        &mut failures,
    );
    check(
        out_aff.stats.tier_wins.affine >= 1,
        "phase1c: the ladder credits the affine tier for the win",
        &mut failures,
    );

    // ---------------- Phase 1d gate: division/remainder (v2.11) ------
    // The last unmodeled ALU class, in the term language at last. The
    // by-2ᵏ identities are ALGEBRA (Hacker's Delight §10-1's bias trick
    // for the signed pair); the differential must agree on every input,
    // and the honest skips must say why.
    {
        let t_udiv = Node::UDiv { kids: Rc::new((n_arg(0), n_const(8))) };
        let (tried, accepted) = divrem::probe_divrem(&t_udiv, 64);
        check(
            tried && accepted,
            "phase1d: udiv x/8 → lshr x 3 (closed form + 64-tuple differential)",
            &mut failures,
        );
        let t_urem = Node::URem { kids: Rc::new((n_arg(0), n_const(8))) };
        let (tried2, accepted2) = divrem::probe_divrem(&t_urem, 64);
        check(
            tried2 && accepted2,
            "phase1d: urem x%8 → and x 7",
            &mut failures,
        );
        // sdiv/srem by 64: the bias identity, adversarially checked on
        // negatives, INT_MIN, zero, and positive crossings in ONE gate
        let t_sdiv = Node::SDiv { kids: Rc::new((n_arg(0), n_const(64))) };
        let out_sdiv = divrem::divrem_optimize(&t_sdiv, 64);
        if let Some(ref form) = out_sdiv.best {
            let all_sdiv = [i64::MIN, -13i64, -70, -65, 0, 1, 63, 64, 65, i64::MAX]
                .iter()
                .all(|x| {
                    let env: [u64; 6] = [*x as u64, 0, 0, 0, 0, 0];
                    matches!(divrem::eval_pair(&t_sdiv, form, &env, 64), (Some(a), Some(b)) if a == b)
                });
            check(
                out_sdiv.tried && all_sdiv,
                "phase1d: sdiv x/64 → the ashr/add bias form, exact on INT_MIN…MAX (incl. negatives)",
                &mut failures,
            );
        } else {
            check(false, "phase1d: sdiv x/64 → the ashr/add bias form", &mut failures);
        }
        let t_srem = Node::SRem { kids: Rc::new((n_arg(0), n_const(64))) };
        let out_srem = divrem::divrem_optimize(&t_srem, 64);
        if let Some(ref form) = out_srem.best {
            let all_srem = [i64::MIN, -13i64, -70, -128, -64, 0, 7, 63, 64]
                .iter()
                .all(|x| {
                    let env: [u64; 6] = [*x as u64, 0, 0, 0, 0, 0];
                    matches!(divrem::eval_pair(&t_srem, form, &env, 64), (Some(a), Some(b)) if a == b)
                });
            check(
                out_srem.tried && all_srem,
                "phase1d: srem x/64 → the sub/shl form, exact on negatives",
                &mut failures,
            );
        } else {
            check(false, "phase1d: srem x/64 → the sub/shl form", &mut failures);
        }
        // the honest skips — each reason in the census note
        let (t4, a4) = divrem::probe_divrem(&Node::URem { kids: Rc::new((n_arg(0), n_const(1_000_000))) }, 64);
        check(
            t4 && !a4,
            "phase1d: urem 1000000 (non-2ᵏ) — honest skip, magic needs double width",
            &mut failures,
        );
        let (t5, a5) = divrem::probe_divrem(&Node::SDiv { kids: Rc::new((n_arg(0), n_arg(1))) }, 64);
        check(t5 && !a5, "phase1d: runtime divisor — honest skip", &mut failures);
        let (t6, a6) = divrem::probe_divrem(&Node::SDiv { kids: Rc::new((n_arg(0), n_const(-64))) }, 64);
        check(t6 && !a6, "phase1d: negative divisor (−64 ≠ +64) — honest skip", &mut failures);
        let (t7, a7) = divrem::probe_divrem(&bin("add", n_arg(0), n_const(1)), 64);
        check(!t7 && !a7, "phase1d: no div node — the gate does not fire", &mut failures);
    }
    // a ladder-level job through the FULL pipeline: the divrem tier must
    // win the trust order, carry a witness, and credit tier_wins.divrem.
    // The showcase: xor(urem(a0,16), sdiv(a1,8)) — both nodes swapped in
    // one candidate (udiv-class + sdiv-class), cost10 883 → 25.
    {
        let t_mix = Node::Xor {
            kids: Rc::new((
                Node::URem { kids: Rc::new((n_arg(0), n_const(16))) },
                Node::SDiv { kids: Rc::new((n_arg(1), n_const(8))) },
            )),
        };
        let job_div = Job {
            version: 1,
            budget_ms: 60,
            rules: vec![],
            blocks: vec![block("divwin", false, vec![("%dw", t_mix.clone())])],
        pipelines: vec![],
        };
        let out_div = engine::run_job(&job_div);
        let r_div = find_root(&out_div, "divwin");
        check(
            r_div
                .map(|r| {
                    r.proof_kind == "witness"
                        && engine::oracle_equiv(&t_mix, &r.tree, 64)
                        && omniopt_soul::latency::cost10(&r.tree) < omniopt_soul::latency::cost10(&t_mix)
                        && r.tree.op_name() == "xor" // the non-div spine is preserved
                })
                .unwrap_or(false),
            "phase1d: the ladder accepts the double swap (urem16+sdiv8 → and+lshr-bias), witness",
            &mut failures,
        );
        check(
            out_div.stats.tier_wins.divrem >= 1,
            "phase1d: the ladder credits the divrem tier for the win",
            &mut failures,
        );
        check(
            out_div.stats.divrem_tried >= 1 && out_div.stats.divrem_rewritten >= 1,
            "phase1d: the divrem census stats flow (tried + rewritten)",
            &mut failures,
        );
    }

    // ---------------- Unified cost model --------------------------------
    // One cost language everywhere: the egglog datatype :cost table is
    // emitted from the SAME per-op function the search tiers and the
    // Pareto gate use (cost10 per node: 10×latency + 1 for non-leaves,
    // 0 for leaves). This gate pins the two tables together so they
    // can never drift.
    {
        let consistent = [
            "add", "sub", "mul", "shl", "lshr", "ashr", "and", "or", "xor", "icmp", "sel",
            "arg", "const",
        ]
        .iter()
        .all(|op| {
            let node = match *op {
                "icmp" => Node::Icmp {
                    pred: "eq".into(),
                    kids: Rc::new((n_arg(0), n_const(0))),
                },
                "sel" => Node::Sel {
                    kids: Rc::new((
                        Node::Icmp { pred: "eq".into(), kids: Rc::new((n_arg(0), n_const(0))) },
                        n_arg(1),
                        n_arg(2),
                    )),
                },
                "arg" => n_arg(0),
                "const" => n_const(0),
                o => bin(o, n_arg(0), n_const(1)),
            };
            let leaf = matches!(*op, "arg" | "const");
            omniopt_soul::latency::cost10_op(op)
                == if leaf {
                    0
                } else {
                    10 * omniopt_soul::latency::node_latency(&node) + 1
                }
        });
        check(
            consistent,
            "unified cost: e-graph :cost table ≡ cost10 per node (10×latency + 1, leaves 0)",
            &mut failures,
        );
    }

    // ---------------- Phase 0 gate: the divergence log -------------------
    let ranked = out5.divergence.clone();
    check(
        !ranked.is_empty() && ranked.len() <= 20 && ranked.iter().all(|g| g.search_cost <= g.original_cost),
        "phase0: divergence log ranks ≤20 blocks, search never exceeds original",
        &mut failures,
    );

    // ---------------- oracle self-consistency ---------------------------
    // a DISPROVED pair must be caught (the validator rejects wrong math)
    let wrong = bin("add", n_arg(0), n_const(1));
    let other = bin("add", n_arg(0), n_const(2));
    check(
        matches!(oracle::equiv(&wrong, &other, 64, 64), oracle::Verdict::Disproved(..)),
        "oracle: (x+1) ≢ (x+2) — disproved with a concrete tuple",
        &mut failures,
    );
    // poison awareness: a shift ≥ width must reject
    let poison = bin("shl", n_arg(0), n_const(64));
    check(
        oracle::equiv(&wrong, &poison, 64, 64) == oracle::Verdict::Poison,
        "oracle: shift ≥ width is poison — candidate rejected",
        &mut failures,
    );

    // ---------------- v2.21 · flat program + streaming hash ------------
    // The compiled program (Checker) must agree with the tree walk
    // (oracle::eval, now the differential reference) on EVERY tuple of
    // EVERY corpus tree at every width — the corpus includes the whole
    // poison zoo: shift ≥ width, ÷0, INT_MIN/−1, non-boolean sel cond,
    // arg beyond LEAF_CAP, unparseable const text, and every icmp pred.
    // The streaming VDP hash must reproduce the text-building reference
    // bit-for-bit (the PRNG-seed contract).
    {
        let icmp = |p: &str, a: Node, b: Node| Node::Icmp {
            pred: p.into(),
            kids: Rc::new((a, b)),
        };
        let sel = |c: Node, t: Node, f: Node| Node::Sel {
            kids: Rc::new((c, t, f)),
        };
        let div = |op: &str, a: Node, b: Node| match op {
            "udiv" => Node::UDiv { kids: Rc::new((a, b)) },
            "sdiv" => Node::SDiv { kids: Rc::new((a, b)) },
            "urem" => Node::URem { kids: Rc::new((a, b)) },
            _ => Node::SRem { kids: Rc::new((a, b)) },
        };
        let mut corpus: Vec<Node> = vec![
            // every basic op once
            bin("add", n_arg(0), n_const(-1)),
            bin("sub", n_arg(1), bin("mul", n_arg(0), n_const(1000003))),
            bin("and", bin("or", n_arg(2), n_const(7)), bin("xor", n_arg(3), n_const(5))),
            bin("shl", n_arg(0), n_const(3)),
            bin("lshr", n_arg(1), n_const(31)),  // poison at w ≤ 31
            bin("ashr", n_arg(2), n_const(63)),  // poison at w ≤ 63
            bin("shl", n_arg(0), n_arg(1)),      // runtime-dependent shift amount
            // the poison zoo
            bin("shl", n_arg(0), n_const(64)),   // poison at every width
            div("udiv", n_arg(0), n_const(0)),   // ÷0
            div("sdiv", n_const(-9223372036854775808), n_const(-1)), // INT_MIN/−1 at w=64
            div("urem", n_arg(1), n_arg(2)),     // runtime ÷0
            div("srem", n_arg(0), n_const(-1)),
            div("sdiv", n_arg(3), n_const(3)),
            Node::Arg { idx: 7 }, // beyond LEAF_CAP — poison
            Node::Const { v: "not-a-number".into() }, // unparseable — poison
            Node::Const { v: "18446744073709551615".into() }, // u64 plane
            n_const(-1),
            // every icmp pred
            icmp("eq", n_arg(0), n_arg(1)),
            icmp("ne", n_arg(0), n_arg(1)),
            icmp("ult", n_arg(0), n_const(1)),
            icmp("ule", n_arg(1), n_const(-1)),
            icmp("ugt", n_arg(2), n_arg(3)),
            icmp("uge", n_arg(0), n_const(0)),
            icmp("slt", bin("shl", n_arg(0), n_const(62)), n_const(0)),
            icmp("sle", n_arg(1), bin("ashr", n_arg(1), n_const(1))),
            icmp("sgt", n_arg(2), n_const(-1)),
            icmp("sge", bin("sub", n_arg(3), n_arg(0)), n_const(1)),
            // sel: boolean cond, non-boolean cond (poison), nested
            sel(icmp("slt", n_arg(0), n_const(3)), bin("mul", n_arg(1), n_const(3)), bin("add", n_arg(1), n_const(100))),
            sel(n_const(2), n_arg(0), n_arg(1)), // cond not boolean — poison
            sel(icmp("uge", n_arg(2), n_arg(3)), div("udiv", n_arg(0), n_const(4)), bin("and", n_arg(1), n_const(255))),
        ];
        // random junk for volume (deep, mixed)
        let mut rng = oracle::SplitMix64(0x5EED_2121_F1A7_2121);
        for _ in 0..96 {
            corpus.push(junk_tree(&mut rng, 7, 4));
        }
        // differential: eval (walk) vs Checker (flat) on all tuples, widths
        let set = oracle::tuple_set();
        let mut mism = 0usize;
        let mut hash_mism = 0usize;
        for w in [8u32, 16, 32, 64] {
            for t in &corpus {
                let mut ck = oracle::Checker::new(t, w);
                for env in set.iter() {
                    let a = oracle::eval(t, env, w);
                    let b = ck.eval_env(env);
                    if a != b {
                        mism += 1;
                    }
                }
                if oracle::hash_tree(t, w) != oracle::hash_tree_reference(t, w) {
                    hash_mism += 1;
                }
            }
        }
        check(
            mism == 0,
            &format!("v2.21: flat program ≡ tree walk on {} trees × 4 widths × 64 tuples ({} mismatches)", corpus.len(), mism),
            &mut failures,
        );
        check(
            hash_mism == 0,
            &format!("v2.21: streaming VDP hash ≡ text-built reference on {} trees × 4 widths ({} mismatches)", corpus.len(), hash_mism),
            &mut failures,
        );
        // the free functions keep the walk's contract: outputs()/equiv()
        // over the corpus must equal a manual walk loop
        let mut fn_mism = 0usize;
        for w in [8u32, 16, 32, 64] {
            for t in &corpus {
                let manual: Option<Vec<u64>> = {
                    let mut v = Vec::new();
                    let mut ok = true;
                    for env in set.iter().take(64) {
                        match oracle::eval(t, env, w) {
                            Some(x) => v.push(x),
                            None => {
                                ok = false;
                                break;
                            }
                        }
                    }
                    if ok { Some(v) } else { None }
                };
                if oracle::outputs(t, w, 64) != manual {
                    fn_mism += 1;
                }
            }
        }
        check(
            fn_mism == 0,
            &format!("v2.21: outputs() keeps the walk contract on the corpus ({} mismatches)", fn_mism),
            &mut failures,
        );
    }

    // ---------------- v2.17 · shared e-graph stitching ------------------
    // Co-saturating N blocks of one width in ONE term algebra must give
    // each block exactly what its isolated saturation gives whenever the
    // blocks don't interact — the stitching may only ever find MORE
    // (shared e-classes), never something different. Three blocks that
    // do not share subterms: shared-run vs isolated-run, root for root.
    {
        let sh1 = bin("mul", n_arg(0), n_const(2));
        let sh2 = bin("xor", bin("xor", n_arg(1), n_const(5)), n_const(5));
        let sh3 = bin("add", bin("mul", n_arg(2), n_const(3)), bin("mul", n_arg(2), n_const(5)));
        let job_shared = Job {
            version: 1,
            budget_ms: 60,
            rules: vec![],
            blocks: vec![
                region_block("modP", "sh1", false, vec![("%s1", sh1.clone())]),
                region_block("modP", "sh2", false, vec![("%s2", sh2.clone())]),
                region_block("modQ", "sh3", false, vec![("%s3", sh3.clone())]),
            ],
        pipelines: vec![],
        };
        let out_shared = engine::run_job(&job_shared);
        let outs_iso: Vec<_> = [sh1, sh2, sh3]
            .into_iter()
            .enumerate()
            .map(|(k, t)| {
                engine::run_job(&Job {
                    version: 1,
                    budget_ms: 60,
                    rules: vec![],
                    blocks: vec![region_block(if k == 2 { "modQ" } else { "modP" }, &format!("sh{}", k + 1), false, vec![(format!("%s{}", k + 1).as_str(), t)])],
        pipelines: vec![],
                })
            })
            .collect();
        let same = ["sh1", "sh2", "sh3"].iter().enumerate().all(|(k, lbl)| {
            let a = find_root(&out_shared, lbl);
            let b = find_root(&outs_iso[k], lbl);
            match (a, b) {
                (Some(x), Some(y)) => x.after == y.after && x.proof_kind == y.proof_kind,
                (None, None) => true,
                _ => false,
            }
        });
        check(
            same,
            "v2.17 stitch: co-saturated shared e-graph ≡ isolated saturations for non-interacting blocks",
            &mut failures,
        );
        check(
            out_shared.stats.stitched_regions == 3,
            "v2.17 stitch: the region census flows (stitched_regions)",
            &mut failures,
        );
    }

    // ---------------- v2.17 · the multi-pass cascade --------------------
    // THE flagship gate. Two "modules" (different functions), one job:
    //   modA:cascA — x-(x&1), a 4-node tree: pass 1 (base rules) cannot
    //     touch it; pass 2's enumeration finds and(x,~1) and Phase 3
    //     induces the rule; pass 3 re-saturates with it.
    //   modB:cascB — a VALUE-context tree carrying the same shape inside:
    //     (x-(x&1)) + y + z. No base rule and no cheaper search form
    //     exists (the low bit must die while the rest survives — that IS
    //     the induced rule's shape), so modB's win comes from pass 3's
    //     re-saturation: the reified rule fires ACROSS modules with a
    //     chain proof citing learned:<id> — the domino, in one run.
    {
        let casc_a = bin("sub", n_arg(0), bin("and", n_arg(0), n_const(1)));
        let casc_b = bin(
            "add",
            bin("sub", n_arg(0), bin("and", n_arg(0), n_const(1))),
            bin("add", n_arg(1), n_arg(2)),
        );
        let job_casc = Job {
            version: 1,
            budget_ms: 60,
            rules: vec![],
            blocks: vec![
                region_block("modA", "cascA", false, vec![("%ca", casc_a.clone())]),
                region_block("modB", "cascB", false, vec![("%cb", casc_b.clone())]),
            ],
        pipelines: vec![],
        };
        let out_casc = engine::run_job(&job_casc);
        let ra = find_root(&out_casc, "cascA");
        let rb = find_root(&out_casc, "cascB");
        check(
            ra.map(|r| {
                r.proof_kind == "chain"
                    && r.proof.iter().any(|p| p.axiom.starts_with("learned:"))
                    && engine::oracle_equiv(&casc_a, &r.tree, 64)
            })
            .unwrap_or(false),
            "v2.17 cascade: modA's search discovery is reified and re-proved on modA itself (chain, learned:)",
            &mut failures,
        );
        let rb_ok = rb
            .map(|r| {
                r.proof_kind == "chain"
                    && r.proof.iter().any(|p| p.axiom.starts_with("learned:"))
                    && engine::oracle_equiv(&casc_b, &r.tree, 64)
                    && r.after_latency < r.before_latency
            })
            .unwrap_or(false);
        check(
            rb_ok,
            "v2.17 cascade: the reified rule FIRES on modB (a different function) with a full chain proof — the domino",
            &mut failures,
        );
        check(
            out_casc.stats.reified_rules >= 1 && out_casc.stats.cascade_fired >= 1 && out_casc.stats.resaturated >= 2,
            &format!(
                "v2.17 cascade: the stats flow (reified {}, cascade-fired {}, resaturated {})",
                out_casc.stats.reified_rules, out_casc.stats.cascade_fired, out_casc.stats.resaturated
            ),
            &mut failures,
        );
    }

    // ---------------- v2.17 · plateau moves -----------------------------
    // The single-mutation walk (moves=1) on the ridge tree
    //   xor(add(a0,a1), add(a1,a0))
    // — a commutative swap is cost-NEUTRAL (the ridge), the cancellation
    // behind it kills cost10 33→0. Greedy-only acceptance can never cross
    // a neutral ridge in single-move mode; plateau acceptance can, and
    // the champion register still returns only the strict win.
    {
        let ridge = bin("xor", bin("add", n_arg(0), n_arg(1)), bin("add", n_arg(1), n_arg(0)));
        let out_pl = stochastic::stochastic_optimize_with(&ridge, 64, &[], 1);
        let champ_ok = out_pl
            .best
            .as_ref()
            .map(|b| omniopt_soul::latency::cost10(b) == 0 && engine::oracle_equiv(&ridge, b, 64))
            .unwrap_or(false);
        check(
            out_pl.plateau_moves >= 1 && champ_ok,
            &format!(
                "v2.17 plateau: single-mutation walk crosses the cost-neutral ridge ({} plateau moves) and registers the kill",
                out_pl.plateau_moves
            ),
            &mut failures,
        );
        // safety: with plateau moves ON, the default 3-move walk on the
        // junk corpus can never return a non-Pareto champion (the gate
        // never regresses) — covered by the phase2 gates above; here the
        // mechanism's bookkeeping itself is pinned: two runs, identical
        let out_pl2 = stochastic::stochastic_optimize_with(&ridge, 64, &[], 1);
        check(
            json::to_string(&out_pl.best) == json::to_string(&out_pl2.best)
                && out_pl.plateau_moves == out_pl2.plateau_moves,
            "v2.17 plateau: the walk stays bit-deterministic with plateau acceptance",
            &mut failures,
        );
    }

    // ---------------- v2.26 · the known-bits LATTICE (fused) --------------
    // The sibling line's v2.20 e-graph plane, fused onto this engine:
    // per-class (zeros, ones) recomputed in rebuild(), unlocking THREE
    // union-fired rewrites. This is the CLASS-WIDE complement to the
    // v2.25 per-node tree plane (bits.rs): a fact needs only ONE of the
    // two planes to fire. Gates mirror the v2.25 trio: fires / demanded-
    // bits / refused / disjoint-or / impossible-icmp + census counted.
    // v2.26 — the lattice census for the status line (the known-bits
    // CLASS plane: unions fired inside saturate across all gate graphs).
    // Declared in selftest scope BEFORE first use; the status line at
    // the tail reads it.
    let mut lattice_gate_unions = 0u64;
    {
        use omniopt_soul::eggcore::{ClassId, EGraph as Core};
        let mk = |tree: &Node| -> (Core, ClassId) {
            let mut g = Core::new(64);
            let root = g.insert_tree(tree).expect("insert");
            g.compile_rules(&[], &[]).expect("compile");
            (g, root)
        };

        // (1) x & full-mask → x
        let and_full = bin("and", bin("or", n_arg(0), n_const(8)), n_const(-1)); // 0xFF..FF
        {
            let (mut g, _root) = mk(&and_full);
            g.saturate(omniopt_soul::wasmtime::Instant::now() + omniopt_soul::wasmtime::Duration::from_millis(500));
            let cands = g.extract_candidates(&and_full);
            lattice_gate_unions += g.lattice_unions();
            let dropped = cands.iter().any(|c| omniopt_soul::latency::cost10(c) < omniopt_soul::latency::cost10(&and_full));
            check(
                dropped && g.lattice_unions() >= 1,
                "v2.26 lattice: x & full-mask → x (the AND drops, lattice unions counted)",
                &mut failures,
            );
        }

        // (2) demanded-bits: (x << 1) & 0xFF..FE → x << 1
        // (the same tree their v2.25 tree-plane gate uses — BOTH planes
        // must fire on it; the fused engine now has two shots at it)
        let shifted_mask = bin("and", bin("shl", n_arg(0), n_const(1)), n_const(-2));
        {
            let (mut g, _root) = mk(&shifted_mask);
            g.saturate(omniopt_soul::wasmtime::Instant::now() + omniopt_soul::wasmtime::Duration::from_millis(500));
            let cands = g.extract_candidates(&shifted_mask);
            lattice_gate_unions += g.lattice_unions();
            let improved = cands.iter().any(|c| omniopt_soul::latency::cost10(c) < omniopt_soul::latency::cost10(&shifted_mask));
            let safe = cands.iter().all(|c| engine::oracle_equiv(&shifted_mask, &c, 64));
            check(
                improved && safe,
                "v2.26 lattice: (x << 1) & 0xFF..FE → x << 1 (demanded-bits drop, oracle-equal)",
                &mut failures,
            );
        }

        // (3) refuse: the second mask clears live bits of the FIRST's
        // unknown set — no drop allowed (mirrors their v2.25 refusal gate)
        let live = bin("and", bin("and", n_arg(0), n_const(0x7F)), n_const(0x3F));
        {
            let (mut g, _root) = mk(&live);
            g.saturate(omniopt_soul::wasmtime::Instant::now() + omniopt_soul::wasmtime::Duration::from_millis(500));
            let cands = g.extract_candidates(&live);
            let sound = cands.iter().all(|c| engine::oracle_equiv(&live, &c, 64));
            let no_drop = cands.iter().all(|c| !(omniopt_soul::latency::cost10(c) < omniopt_soul::latency::cost10(&live) && !matches!(c, Node::Arg { .. })));
            check(
                sound && no_drop,
                "v2.26 lattice: a mask clearing live bits is REFUSED (no unsound drop)",
                &mut failures,
            );
        }

        // (4) disjoint or → xor: (a0 & 1) | (a0 & 0xFF..FE)
        let disjoint = bin("or", bin("and", n_arg(0), n_const(1)), bin("and", n_arg(0), n_const(-2)));
        {
            let (mut g, _root) = mk(&disjoint);
            g.saturate(omniopt_soul::wasmtime::Instant::now() + omniopt_soul::wasmtime::Duration::from_millis(500));
            let cands = g.extract_candidates(&disjoint);
            lattice_gate_unions += g.lattice_unions();
            let has_xor = cands.iter().any(|c| {
                matches!(c, Node::Xor { .. }) && engine::oracle_equiv(&disjoint, &c, 64)
            });
            check(
                has_xor,
                "v2.26 lattice: disjoint or collapses to xor (provable, oracle-equal)",
                &mut failures,
            );
        }

        // (5) impossible icmp: ((a0 | 8) ugt 7) → 1
        // (their WPO plane made kids Rc-shared — v2.22 drift, adapted)
        let icmp_tree = Node::Icmp {
            pred: "ugt".into(),
            kids: Rc::new((bin("or", n_arg(0), n_const(8)), n_const(7))),
        };
        {
            let (mut g, _root) = mk(&icmp_tree);
            g.saturate(omniopt_soul::wasmtime::Instant::now() + omniopt_soul::wasmtime::Duration::from_millis(500));
            let cands = g.extract_candidates(&icmp_tree);
            lattice_gate_unions += g.lattice_unions();
            let folded = cands.iter().any(|c| {
                matches!(c, Node::Const { .. }) && engine::oracle_equiv(&icmp_tree, &c, 64)
            });
            check(
                folded && g.lattice_unions() >= 1,
                "v2.26 lattice: impossible ugt folds to a constant (bounds-check deletion)",
                &mut failures,
            );
        }
    }

    // ---------------- v2.26 · uphill tunneling (fused) ---------------------
    // SAFETY gates (the mechanism's contract, pinned directly):
    // (1) champion register stays strict-Pareto with tunneling ON;
    // (2) bit-determinism with tunneling ON (their json plane for the
    // serialization half); (3) the emitted cost can never regress.
    {
        let climb = bin("add",
            bin("xor", n_arg(0), n_arg(1)),
            bin("add", n_arg(1), n_arg(0)));
        let out_tn = stochastic::stochastic_optimize_with(&climb, 64, &[], 3);
        let champ_pareto = out_tn
            .best
            .as_ref()
            .map(|b| omniopt_soul::latency::pareto_improves(b, &climb))
            .unwrap_or(true); // no champion = fine, never worse
        check(
            champ_pareto,
            "v2.26 tunneling: the champion register stays strict-Pareto with uphill acceptance ON",
            &mut failures,
        );
        let out_tn2 = stochastic::stochastic_optimize_with(&climb, 64, &[], 3);
        check(
            json::to_string(&out_tn.best) == json::to_string(&out_tn2.best)
                && out_tn.uphill_moves == out_tn2.uphill_moves
                && out_tn.plateau_moves == out_tn2.plateau_moves
                && out_tn.iterations == out_tn2.iterations,
            "v2.26 tunneling: the walk stays bit-deterministic with uphill acceptance",
            &mut failures,
        );
        let never_worse = out_tn
            .best
            .as_ref()
            .map(|b| omniopt_soul::latency::cost10(b) <= omniopt_soul::latency::cost10(&climb))
            .unwrap_or(true);
        check(
            never_worse,
            "v2.26 tunneling: tunneling can never regress the emitted cost (champion-only output)",
            &mut failures,
        );
    }

    // ---------------- v2.17 · the rule synergy fuzzer -------------------
    // The offline playground: composing commutativity (cost-neutral) with
    // cancellation (needs the swap first) reifies
    //   xor(add(x,y), add(y,x)) → 0
    // as ONE compound dynamic axiom — validated on the 256-tuple set,
    // then fired on a NEW tree through the saturation with a chain proof.
    {
        let report = synergy::run_playground(&[], 12);
        let has_comm_cancel = report
            .compounds
            .iter()
            .any(|c| c.origin.starts_with("synergy:") && c.origin.contains("+"));
        check(
            report.synergies_found >= 1 && has_comm_cancel,
            &format!(
                "v2.17 synergy: the playground finds a composition no single rule achieves ({} synergy(ies), {} reified)",
                report.synergies_found,
                report.compounds.len()
            ),
            &mut failures,
        );
        let compound_valid = report
            .compounds
            .iter()
            .all(|c| induce::validate_rule(&c.lhs, &c.rhs, c.width));
        check(compound_valid, "v2.17 synergy: every compound passes the 256-tuple poisoning defense", &mut failures);
        // the domino: the compound fires on a fresh tree with a chain
        let lib = synergy::merge_with_library(&[], &report, 64);
        let fire_tree = bin(
            "xor",
            bin("add", bin("shl", n_arg(0), n_const(1)), n_arg(1)),
            bin("add", n_arg(1), bin("shl", n_arg(0), n_const(1))),
        );
        let job_syn = Job {
            version: 1,
            budget_ms: 60,
            rules: lib.clone(),
            blocks: vec![region_block("modS", "synwin", false, vec![("%sw", fire_tree.clone())])],
        pipelines: vec![],
        };
        let out_syn = engine::run_job(&job_syn);
        let rs = find_root(&out_syn, "synwin");
        check(
            rs.map(|r| {
                r.proof_kind == "chain"
                    && r.proof.iter().any(|p| p.axiom.starts_with("learned:"))
                    && engine::oracle_equiv(&fire_tree, &r.tree, 64)
                    && omniopt_soul::latency::cost10(&r.tree) < omniopt_soul::latency::cost10(&fire_tree)
            })
            .unwrap_or(false),
            "v2.17 synergy: the compound fires on a NEW tree with a chain proof (the permanent matrix grows)",
            &mut failures,
        );
    }

    // ---------------- v2.25 · the known-bits plane -----------------------
    // (hoisted: the status line below reports this tier's census)
    let mut bits_gate_fired = 0u32;
    let mut bits_gate_tried = 0u32;
    let mut bits_gate_verified = 0u32;
    // Three gates: (1) the tier FIRES on a masked tree and the rewrite
    // is cheaper + oracle-equal (the engine's own RootWork arbitration
    // already gates emission; here we pin the whole pipeline end-to-end);
    // (2) the bounds-check deletion — the paste's "delete overflow/bounds
    // checks" class, at tree granularity; (3) the HONEST side: a mask
    // that would clear a possibly-live bit must NOT fire (the analysis
    // refusing a tempting-but-wrong rewrite is the plane's safety story).
    {
        // (1) dead mask: (a << 1) & 0xFFFF_FFFF_FFFF_FFFE — the AND clears
        // only bit 0, which the shift already guarantees is zero: the
        // demanded-bits drop fires, the oracle confirms.
        let masked = bin(
            "and",
            bin("shl", n_arg(0), n_const(1)),
            n_const(-2), // 0xFFFF...FFFE at w64
        );
        let job_bits = Job {
            version: 1,
            budget_ms: 60,
            rules: vec![],
            blocks: vec![block("bitswin", false, vec![("%bm", masked.clone())])],
        pipelines: vec![],
        };
        let out_bits = engine::run_job(&job_bits);
        bits_gate_fired += out_bits.stats.bits_fired;
        bits_gate_tried += out_bits.stats.bits_tried;
        bits_gate_verified += out_bits.stats.bits_rewritten;
        let rb = find_root(&out_bits, "bitswin");
        check(
            rb.map(|r| {
                engine::oracle_equiv(&masked, &r.tree, 64)
                    && omniopt_soul::latency::cost10(&r.tree) < omniopt_soul::latency::cost10(&masked)
            })
            .unwrap_or(false),
            "v2.25 bits: the dead-mask drop fires end-to-end (cheaper + oracle-equal)",
            &mut failures,
        );

        // (2) bounds-check deletion: ((a | 8) ugt 7) selects x or y —
        // the icmp's operand provably ≥ 8 > 7, so the icmp folds to 1 and
        // the select collapses to its true arm.
        let a_or_8 = bin("or", n_arg(0), n_const(8));
        let bound = Node::Icmp {
            pred: "ugt".into(),
            kids: std::rc::Rc::new((a_or_8.clone(), n_const(7))),
        };
        let sel = Node::Sel {
            kids: std::rc::Rc::new((
                bound.clone(),
                bin("add", n_arg(1), n_const(100)),
                bin("mul", n_arg(1), n_const(3)),
            )),
        };
        let job_sel = Job {
            version: 1,
            budget_ms: 60,
            rules: vec![],
            blocks: vec![block("selwin", false, vec![("%bs", sel.clone())])],
        pipelines: vec![],
        };
        let out_sel = engine::run_job(&job_sel);
        bits_gate_fired += out_sel.stats.bits_fired;
        bits_gate_tried += out_sel.stats.bits_tried;
        bits_gate_verified += out_sel.stats.bits_rewritten;
        let rs = find_root(&out_sel, "selwin");
        check(
            rs.map(|r| engine::oracle_equiv(&sel, &r.tree, 64)
                    && omniopt_soul::latency::cost10(&r.tree) < omniopt_soul::latency::cost10(&sel))
                .unwrap_or(false),
            "v2.25 bits: the provable-bounds icmp folds and the select collapses",
            &mut failures,
        );

        // (3) the refusal: (a & 0x7F) — the mask clears live bits of an
        // unknown a; the analysis must NOT drop it. Run the tier directly.
        let live_mask = bin("and", n_arg(0), n_const(0x7F));
        let out_ref = bits::bits_optimize(&live_mask, 64);
        check(
            out_ref.fired == 0 && !out_ref.rewritten && out_ref.best.is_none(),
            "v2.25 bits: a mask clearing live bits is REFUSED (no unsound drop)",
            &mut failures,
        );
        // and the direct-fire census (the status line's numbers, pinned)
        let out_dir = bits::bits_optimize(&masked, 64);
        check(
            out_dir.fired >= 1 && out_dir.rewritten && out_dir.best.is_some(),
            "v2.25 bits: the tier's own census (fired/verified) counts honestly",
            &mut failures,
        );
    }

    // ---------------- v2.20 · the OMNIJSON plane ------------------------
    // The serialization plane is in-house (json.rs + the job.rs codecs).
    // Its own gates: the emission byte-shapes, writer determinism across
    // the full output, the decode∘encode identity on the rules plane, the
    // refusal corpus (the strictness serde never gave), the key-path
    // error plane, and the number plane's i64 fidelity.
    {
        // 1. the compact/pretty shapes byte-match the documented serde_json forms
        let ps = job::ProofStep {
            step: 1,
            axiom: "comm-add".into(),
            a: "(+ a0 a1)".into(),
            b: "(+ a1 a0)".into(),
        };
        check(
            json::to_string(&ps)
                == "{\"step\":1,\"axiom\":\"comm-add\",\"a\":\"(+ a0 a1)\",\"b\":\"(+ a1 a0)\"}",
            "v2.20 json: compact emission matches the serde_json byte shape",
            &mut failures,
        );
        check(
            json::to_string_pretty(&ps)
                == "{\n  \"step\": 1,\n  \"axiom\": \"comm-add\",\n  \"a\": \"(+ a0 a1)\",\n  \"b\": \"(+ a1 a0)\"\n}",
            "v2.20 json: pretty emission matches the serde_json byte shape",
            &mut failures,
        );
        // 2. the full run output parses to ONE value tree in both forms
        //    (writer determinism — compact and pretty are the same value)
        let compact = json::to_string(&out5);
        let pretty = json::to_string_pretty(&out5);
        match (json::parse(&compact), json::parse(&pretty)) {
            (Ok(vc), Ok(vp)) => check(
                vc == vp,
                "v2.20 json: the full output parses to one value tree in both forms",
                &mut failures,
            ),
            _ => check(false, "v2.20 json: the full output must parse in both forms", &mut failures),
        }
        // 3. rules round-trip: encode → parse → decode → encode is the identity
        let rich_lhs = Node::Sel {
            kids: Rc::new((
                Node::Icmp {
                    pred: "slt".into(),
                    kids: Rc::new((n_arg(0), n_const(-3))),
                },
                n_arg(1),
                Node::SRem {
                    kids: Rc::new((n_arg(2), n_const(4))),
                },
            )),
        };
        let rich_rhs = Node::Xor {
            kids: Rc::new((
                n_arg(0),
                Node::And {
                    kids: Rc::new((n_arg(1), n_arg(2))),
                },
            )),
        };
        let rich_rules = vec![job::LearnedRule {
            id: "00000000".into(),
            width: 64,
            lhs: rich_lhs,
            rhs: rich_rhs,
            origin: "selftest:omnijson".into(),
            hits: 4294967295,
        }];
        let rt_text = json::to_string(&rich_rules);
        let rt_ok = match job::rules_from_json(&rt_text) {
            Ok(back) => json::to_string(&back) == rt_text,
            Err(_) => false,
        };
        check(
            rt_ok,
            "v2.20 json: rules encode→decode→encode is the identity (every leaf plane)",
            &mut failures,
        );
        // 4. the refusal corpus — each malformed job refuses with the RIGHT reason
        let rejects: &[(&str, &str)] = &[
            ("{\"version\":1,", "end of input"),
            ("{\"version\":1} x", "trailing"),
            (
                "{\"version\":1,\"version\":1,\"blocks\":[]}",
                "duplicate key",
            ),
            (
                "{\"version\":1,\"blocks\":[],\"extra\":1}",
                "unknown field",
            ),
            ("{\"version\":2,\"blocks\":[]}", "unsupported"),
            (
                "{\"version\":1,\"budgetMs\":2.5,\"blocks\":[]}",
                "must be an integer",
            ),
            (
                "{\"version\":99999999999999999999,\"blocks\":[]}",
                "i64 plane",
            ),
            (
                "{\"version\":1,\"blocks\":[{\"fn\":\"f\",\"label\":\"l\",\"width\":64,\"roots\":[{\"id\":\"%t\",\"tree\":{\"op\":\"sh1\",\"kids\":[]}}]}]}",
                "unknown op",
            ),
            (
                "{\"version\":1,\"blocks\":[{\"fn\":\"f\",\"label\":\"l\",\"width\":64,\"roots\":[{\"id\":\"%t\",\"tree\":{\"op\":\"const\",\"v\":\"abc\"}}]}]}",
                "two's-complement",
            ),
        ];
        let mut corpus_ok = true;
        for (input, needle) in rejects {
            match parse_job(input) {
                Ok(_) => {
                    corpus_ok = false;
                    eprintln!("  [json-corpus] {:?} was ACCEPTED", input);
                }
                Err(e) => {
                    if !e.contains(needle) {
                        corpus_ok = false;
                        eprintln!(
                            "  [json-corpus] {:?} rejected but the message lacks {:?}: {}",
                            input, needle, e
                        );
                    }
                }
            }
        }
        check(
            corpus_ok,
            "v2.20 json: the refusal corpus (9 malformed jobs refuse with the right reason)",
            &mut failures,
        );
        // 5. the key-path error plane: the failure names the exact field
        let bad = "{\"version\":1,\"blocks\":[{\"fn\":\"f\",\"label\":\"l\",\"width\":64,\"roots\":[{\"id\":\"%a\",\"tree\":{\"op\":\"add\",\"kids\":[{\"op\":\"arg\",\"idx\":0},{\"op\":\"sh1\"}]}}]}]}";
        match parse_job(bad) {
            Err(e) => check(
                e.contains("blocks[0].roots[0].tree.add.kids[1]") && e.contains("unknown op"),
                &format!("v2.20 json: the error plane names the field path ({})", e),
                &mut failures,
            ),
            Ok(_) => check(false, "v2.20 json: the path case must reject", &mut failures),
        }
        // 6. the depth cap
        let deep = format!("{}1{}", "[".repeat(2000), "]".repeat(2000));
        match json::parse(&deep) {
            Err(e) => check(
                e.to_string().contains("cap"),
                "v2.20 json: the depth cap refuses a 2000-deep nest",
                &mut failures,
            ),
            Ok(_) => check(false, "v2.20 json: the depth cap must refuse", &mut failures),
        }
        // 7. the number plane: i64 bounds decode exactly, no float demotion
        let ok_nums = match json::parse("[0,-1,9223372036854775807,-9223372036854775808,1.5]") {
            Ok(json::Json::Arr(a)) => {
                a.len() == 5
                    && matches!(a[0], json::Json::Int(0))
                    && matches!(a[1], json::Json::Int(-1))
                    && matches!(a[2], json::Json::Int(i64::MAX))
                    && matches!(a[3], json::Json::Int(i64::MIN))
                    && matches!(a[4], json::Json::Float(f) if f == 1.5)
            }
            _ => false,
        };
        check(
            ok_nums,
            "v2.20 json: the number plane (i64 bounds exact, floats kept floats)",
            &mut failures,
        );
        // 8. f64 emission: the ms plane's ryu byte shape (integral → .0)
        let mut w = json::Writer::compact();
        w.f64_val(926.0);
        w.buf.push(' ');
        w.f64_val(926.4317);
        check(
            w.into_string() == "926.0 926.4317",
            "v2.20 json: f64 emission matches the ryu byte shape on the ms plane",
            &mut failures,
        );
        // 9. \u escapes: BMP + surrogate pair
        match json::parse("\"\\u0041\\u00e9\\ud83d\\ude00\"") {
            Ok(json::Json::Str(s)) => check(
                s == "Aé😀",
                "v2.20 json: \\u escapes decode (BMP + surrogate pair)",
                &mut failures,
            ),
            _ => check(false, "v2.20 json: \\u escapes must decode", &mut failures),
        }
    }

    // ---------------- v2.27 · the alien plane + clean-slate synthesis ----
    {
        // 1. the intrinsics are first-class terms: purity + differential
        let (pure_ok, wrong_rejected) = {
            let orig = bin("xor", n_arg(0), n_const(0xFF));
            let cand = Node::Ctpop {
                kids: Rc::new(Node::Xor {
                    kids: Rc::new((n_arg(0), n_const(0xFF))),
                }),
            };
            (
                spec_extract::spec_is_pure(&cand, 64),
                oracle::equiv(&orig, &cand, 64, 64) == oracle::Verdict::Proved(64),
            )
        };
        check(
            pure_ok,
            "v2.27 intrinsics: the purity gate runs on alien trees",
            &mut failures,
        );
        // popcount(x ^ 0xFF) is NOT x ^ 0xFF — the differential must REJECT
        check(
            !wrong_rejected,
            "v2.27 intrinsics: the differential rejects a wrong intrinsic candidate",
            &mut failures,
        );
        // 2. the ALIEN walk: deterministic, champion-gated
        let alien_tree = bin(
            "xor",
            bin("and", n_arg(0), n_const(0xFF)),
            bin("and", n_arg(0), n_const(0xFF00)),
        );
        let a1 = stochastic::stochastic_optimize_alien(&alien_tree, 32, &[]);
        let a2 = stochastic::stochastic_optimize_alien(&alien_tree, 32, &[]);
        check(
            a1.oracle_checks == a2.oracle_checks
                && a1.iterations == a2.iterations
                && a1.zero_seeded == a2.zero_seeded,
            "v2.27 alien: two runs are bit-identical (determinism contract)",
            &mut failures,
        );
        check(
            a1.best
                .as_ref()
                .map(|b| omniopt_soul::latency::pareto_improves(b, &alien_tree))
                .unwrap_or(true),
            "v2.27 alien: the champion register only ever holds strict-Pareto wins",
            &mut failures,
        );
        // 3. the semantic spec: detach → fingerprint → identity
        let spec_tree = bin(
            "add",
            bin("mul", n_arg(0), n_const(3)),
            bin("mul", n_arg(0), n_const(5)),
        );
        let s1 = spec_extract::extract_spec("probe", "probe", 64, std::slice::from_ref(&spec_tree));
        let s2 = spec_extract::extract_spec("probe", "probe", 64, std::slice::from_ref(&spec_tree));
        check(
            s1.is_some()
                && s2.is_some()
                && spec_extract::spec_hash(s1.as_ref().unwrap())
                    == spec_extract::spec_hash(s2.as_ref().unwrap()),
            "v2.27 spec: the detach is deterministic (content hash stable)",
            &mut failures,
        );
        check(
            s1.as_ref()
                .map(|sp| sp.fingerprint.len() == 1 && sp.fingerprint[0].len() == 64)
                .unwrap_or(false),
            "v2.27 spec: the ORACLEFLAT fingerprint is the 64-tuple truth vector",
            &mut failures,
        );
        // 4. clean-synth: the generators run against the SPEC alone
        if let Some(spec) = &s1 {
            let cs = clean_synth::clean_synth(&spec_tree, spec, 64, &[]);
            check(
                cs.tried[0] && cs.tried[3],
                "v2.27 clean-synth: the closed-form and alien generators both ran",
                &mut failures,
            );
            check(
                cs.best
                    .as_ref()
                    .map(|t| {
                        oracle::equiv(&spec_tree, t, 64, 64) == oracle::Verdict::Proved(64)
                    })
                    .unwrap_or(true),
                "v2.27 clean-synth: every emitted candidate passed the 64-tuple differential",
                &mut failures,
            );
        }
        // 5. v2.34 — the census WIRED: clean_tried / clean_won /
        //    clean_winners and the alien counters were computed since
        //    v2.27 but never reached the Stats JSON (every e2e driver
        //    read None). One real job with the flag on: the counts must
        //    land in the emitted contract, and the per-generator wins
        //    must sum to cleanWon (the enumeration-order contract:
        //    [closed-form, decision-tree, anf-bitslice, alien]). The
        //    affine probe (3x+5x) deterministically wins via closed-form.
        {
            engine::set_clean_synth(true);
            let census_job = Job {
                version: 1,
                budget_ms: 100,
                rules: vec![],
                blocks: vec![block(
                    "census",
                    true,
                    vec![("census.root", spec_tree.clone())],
                )],
                pipelines: vec![],
            };
            let out_c = engine::run_job(&census_job);
            let st = &out_c.stats;
            check(
                st.clean_tried >= 1,
                "v2.34 census: cleanTried reaches Stats (the v2.27 counter finally emits)",
                &mut failures,
            );
            let wsum: u32 = st.clean_winners.iter().sum();
            check(
                wsum == st.clean_won && st.clean_won >= 1,
                "v2.34 census: per-generator wins sum to cleanWon, and the affine probe wins ≥1",
                &mut failures,
            );
            // the winner slot is the ARBITER's (the generators race in
            // order and a later strict improvement takes the crown) — the
            // contract is the accounting, not a named generator
            check(
                st.clean_winners.iter().all(|&w| w <= st.clean_won),
                "v2.34 census: no generator slot exceeds cleanWon (accounting sanity)",
                &mut failures,
            );
        }
        // 6. the omniopt-vdp proof gate: the certificate round-trip (the
        //    independent verifier runs INSIDE the gate before any splice)
        {
            let orig = bin("mul", n_arg(0), n_const(2));
            let cand = bin("add", n_arg(0), n_arg(0));
            match clean_synth::vdp_proof_gate(&orig, &cand, 64) {
                clean_synth::VdpGate::Proved(kind) => {
                    check(
                        kind == "affine-ring",
                        "v2.27 vdp gate: x·2 ≡ x+x closes with an affine-ring certificate",
                        &mut failures,
                    );
                }
                _ => check(
                    false,
                    "v2.27 vdp gate: x·2 ≡ x+x must close symbolically",
                    &mut failures,
                ),
            }
            let o2 = bin("add", n_arg(0), n_const(1));
            let c2 = bin("add", n_arg(0), n_const(2));
            check(
                matches!(clean_synth::vdp_proof_gate(&o2, &c2, 8), clean_synth::VdpGate::Refuted),
                "v2.27 vdp gate: x+1 vs x+2 is REFUTED (fail-closed)",
                &mut failures,
            );
            let intr = Node::Ctpop { kids: Rc::new(n_arg(0)) };
            let same = Node::Ctpop { kids: Rc::new(n_arg(0)) };
            check(
                matches!(
                    clean_synth::vdp_proof_gate(&intr, &same, 64),
                    clean_synth::VdpGate::OutOfScope
                ),
                "v2.27 vdp gate: intrinsic-bearing pairs are honestly out of scope (the oracle differential owns them)",
                &mut failures,
            );
        }
        // 5. the flat program ≡ the tree walk on the intrinsics
        {
            let t = Node::ClMul {
                kids: Rc::new((n_arg(0), n_const(0b1101))),
            };
            let set = oracle::tuple_set();
            let mut ok = true;
            let mut ck = oracle::Checker::new(&t, 64);
            for env in set.iter() {
                let flat = ck.eval_env(env);
                let walk = oracle::eval(&t, env, 64);
                ok &= flat == walk;
            }
            check(
                ok,
                "v2.27 intrinsics: the flat program and the tree walk agree on clmul",
                &mut failures,
            );
        }
    }

    // ---------------- v2.30: genesis — the universal state plane ------
    // The additive plane: the engine's frozen numbers above are
    // untouched; genesis gets its own gate set and summary segment.
    let (g_mem_atoms, g_mem_stores, g_mem_fires, g_mem_cx, g_reg_atoms, g_cryst, g_bridge_ok) = {
        let mut rng = omniopt_soul::oracle::SplitMix64(0xDEAD_BEEF_CAFE_BABE);
        let cfg = genesis::GenesisConfig::default();

        // gate 1 — the memory plane: dead store elision + the pinned
        // trace surviving + Read-over-Write fold, all verified by the
        // (Trace, Mem, Regs) battery
        let mc = genesis::memory_showcase();
        let stores_before = genesis::count_stores(&mc);
        let mspec = genesis::TransitionSpec {
            n_args: mc.n_args,
            width: mc.width,
            orig: mc,
        };
        let mres = genesis::synthesize_any_code(&mspec, &cfg, &mut rng);
        let stores_after = genesis::count_stores(&mres.best);
        check(
            stores_after < stores_before
                && mres.memory_axiom_fires >= 1
                && mres.final_battery_failures == 0,
            "v2.30 genesis: McCarthy axioms elide the dead store (2→1), trace pinned, battery clean",
            &mut failures,
        );
        check(
            mres.best.arena.len() <= mspec.orig.arena.len(),
            "v2.30 genesis: the transition never grows",
            &mut failures,
        );

        // gate 2 — the regs plane: crystallization collapses the
        // self-dup gates (And(x,x)→x, Xor(x,x)→0) and DCE sweeps them
        let rc = genesis::regs_showcase();
        let rspec = genesis::TransitionSpec {
            n_args: rc.n_args,
            width: rc.width,
            orig: rc,
        };
        let rres = genesis::synthesize_any_code(&rspec, &cfg, &mut rng);
        check(
            rres.best.arena.len() < rspec.orig.arena.len() && rres.crystallized >= 1,
            "v2.30 genesis: crystallization collapses the self-dup gates (MDL pressure works)",
            &mut failures,
        );
        check(
            rres.final_battery_failures == 0,
            "v2.30 genesis: the collapsed circuit stays battery-equivalent",
            &mut failures,
        );

        // gate 3 — the bridge: the CEGIS showcase tree, bit-blasted to
        // the atom basis, must agree with the main oracle's tree walk
        let tree = genesis::bridge_showcase_tree();
        let bc = genesis::node_to_circuit(&tree, 64).unwrap();
        let mut bridge_ok = true;
        for t in genesis::corner_tuples(bc.n_args) {
            let gs = genesis::eval_circuit(&bc, &t).unwrap();
            let reg_out: u64 = {
                let mut out = 0u64;
                for (k, &w) in bc.regs_out.iter().enumerate() {
                    out |= gs.w[w as usize].unwrap() << k;
                }
                out
            };
            let mut env6 = [0u64; 6];
            for (k, v) in t.iter().take(6).enumerate() {
                env6[k] = *v;
            }
            let tree_out = omniopt_soul::oracle::eval(&tree, &env6, 64).unwrap_or(0);
            if reg_out != tree_out {
                bridge_ok = false;
                break;
            }
        }
        check(
            bridge_ok,
            "v2.30 genesis: the bit-blasted adder/xor bridge ≡ the main oracle on every corner",
            &mut failures,
        );
        // the sliced window count on the memory showcase (the
        // anti-explosion decomposition is wired and exercised)
        let n_windows = genesis::slice_at_barriers(&mspec.orig).len();
        check(
            n_windows >= 1,
            "v2.30 genesis: trace-barrier slicing cuts the showcase into windows",
            &mut failures,
        );

        (
            mres.best.arena.len() as u32,
            stores_after as u32,
            mres.memory_axiom_fires,
            mres.final_battery_failures,
            rres.best.arena.len() as u32,
            rres.crystallized,
            bridge_ok as u32,
        )
    };

    // ---------------- v2.31: the lift plane (whole pipelines) --------
    // The additive plane, same discipline as genesis: the frozen
    // numbers above are untouched; the lift plane gets its own gates.
    // Three showcase pipelines exercise the strategies end-to-end
    // THROUGH the job pipeline (run_job), not by calling lift.rs
    // directly — the integration clause is itself what's under test.
    let (lp_total, lp_fired, lp_stores_b, lp_stores_a, lp_checks, lp_ok, lp_synth_roots) = {
        use omniopt_soul::lift::{Pipeline, Stmt, load_slot};
        let arg = |i: u32| omniopt_soul::job::Node::Arg { idx: i };
        let konst = |v: i64| omniopt_soul::job::Node::Const { v: v.to_string().into() };
        let bin = |op: &str, a: omniopt_soul::job::Node, b: omniopt_soul::job::Node| {
            omniopt_soul::job::bin_node(op, (a, b)).unwrap()
        };
        let icmp_eq = |a: omniopt_soul::job::Node, b: omniopt_soul::job::Node| omniopt_soul::job::Node::Icmp {
            pred: "eq".into(),
            kids: std::rc::Rc::new((a, b)),
        };

        // SHOWCASE 1 — the directive's marquee: build → filter → sum.
        // Four 1-bit elements into buf 0; keep = bit==1 (the filter
        // mask); sum = the popcount over the kept bits. Two loops in
        // the source world; here one pipeline whose temps must die.
        let mk_filter_sum = |name: &str| {
            let mut stmts = Vec::new();
            // build: temp[i] := (arg0 >> i) & 1
            for i in 0..4u32 {
                stmts.push(Stmt::Store {
                    buf: 0,
                    idx: i,
                    val: bin("and", bin("lshr", arg(0), konst(i as i64)), konst(1)),
                });
            }
            // filter: keep[i] := temp[i] (already boolean — the mask is
            // the identity here; the Filter statement still records the
            // spine so PACK sees it)
            for i in 0..4u32 {
                stmts.push(Stmt::Filter {
                    dst: 0x100 + i,
                    cond: icmp_eq(arg(load_slot(0, i)), konst(1)),
                    keep: arg(load_slot(0, i)),
                });
            }
            // sum: acc := keep0 + keep1 + keep2 + keep3
            let mut acc = arg(0x100);
            for i in 1..4u32 {
                acc = bin("add", acc, arg(0x100 + i));
            }
            stmts.push(Stmt::Let { dst: 0x200, val: acc });
            Pipeline {
                name: name.into(),
                n_args: 2,
                elem_bits: 1,
                stmts,
                outs: vec![0x200],
            }
        };
        let p_filter_sum = mk_filter_sum("filter-sum");

        // SHOWCASE 2 — the bounded-key table: two stores keyed by the
        // same masked arg (the direct-map shape)
        let p_table = Pipeline {
            name: "bounded-table".into(),
            n_args: 2,
            elem_bits: 8,
            stmts: vec![
                Stmt::Store { buf: 1, idx: 0, val: bin("and", arg(0), konst(0xF)) },
                Stmt::Store { buf: 1, idx: 1, val: bin("and", arg(1), konst(0xF)) },
                Stmt::Let { dst: 0x200, val: bin("add", arg(load_slot(1, 0)), arg(load_slot(1, 1))) },
            ],
            outs: vec![0x200],
        };

        // SHOWCASE 3 — an escaping-temp pipeline (fusion must REFUSE:
        // the element survives to the plane and the outs read it)
        let p_escape = Pipeline {
            name: "escaping-temp".into(),
            n_args: 2,
            elem_bits: 8,
            stmts: vec![
                Stmt::Store { buf: 0, idx: 0, val: bin("add", arg(0), konst(7)) },
                Stmt::Emit { tag: 1, payload: arg(load_slot(0, 0)) },
            ],
            outs: vec![load_slot(0, 0)],
        };

        // SHOWCASE 4 (v2.32) — the dead-overwrite pipeline: the SAME
        // element stored twice, NO read between them; the OUTS include
        // the load slot itself (the element is plane-observable) so
        // FUSE must refuse — only the genesis McCarthy axiom
        // Write(Write(M,A,V1),A,V2) → Write(M,A,V2) can prove the
        // FIRST store dead (same address wires — the v2.32 const
        // canonicalization — no intervening load), delete it, and keep
        // the second: the observable plane reads the surviving value.
        // The final-plane observer sees ONLY the last write either way,
        // so the rewrite is sound and the store count drops 2→1.
        let p_dead = Pipeline {
            name: "dead-overwrite".into(),
            n_args: 2,
            elem_bits: 8,
            stmts: vec![
                Stmt::Store { buf: 0, idx: 2, val: bin("add", arg(0), konst(3)) },
                Stmt::Store { buf: 0, idx: 2, val: bin("add", arg(1), konst(5)) },
                Stmt::Let { dst: 0x201, val: bin("xor", arg(load_slot(0, 2)), konst(1)) },
            ],
            outs: vec![load_slot(0, 2), 0x201],
        };

        // SHOWCASE 5 (v2.33) — the unrolled arithmetic chain: a loop's
        // unrolled body as five single-reader constant-add Lets. CLOSE
        // folds the chain to ONE Let (head + Σc) — the recurrence-
        // closing strategy's first live fire (the v2.31 close refused
        // every shape; the honest empty gate is gone).
        let p_chain = Pipeline {
            name: "unrolled-chain".into(),
            n_args: 2,
            elem_bits: 64,
            stmts: vec![
                Stmt::Let { dst: 0x300, val: arg(0) },
                Stmt::Let { dst: 0x301, val: bin("add", arg(0x300), konst(7)) },
                Stmt::Let { dst: 0x302, val: bin("add", arg(0x301), konst(9)) },
                Stmt::Let { dst: 0x303, val: bin("add", arg(0x302), konst(11)) },
                Stmt::Let { dst: 0x304, val: bin("add", arg(0x303), konst(13)) },
                Stmt::Let { dst: 0x305, val: bin("add", arg(0x304), konst(15)) },
                Stmt::Let { dst: 0x306, val: bin("xor", arg(0x305), arg(1)) },
            ],
            outs: vec![0x306],
        };

        // SHOWCASE 6 (v2.33) — the WIDE dead-overwrite: the same genesis
        // marquee at elem_bits=32 — the v2.33 wide-element lanes (4 byte
        // stores per element, first-fit slot addressing). The v2.32
        // plane REFUSED this pipeline outright (word.len()>8); now it
        // lowers, the McCarthy axiom proves the first store's byte set
        // dead, and the projection fires.
        let p_wide = Pipeline {
            name: "wide-dead-overwrite".into(),
            n_args: 2,
            elem_bits: 32,
            stmts: vec![
                Stmt::Store { buf: 0, idx: 0, val: bin("add", arg(0), konst(3)) },
                Stmt::Store { buf: 0, idx: 0, val: bin("add", arg(1), konst(5)) },
                Stmt::Let { dst: 0x401, val: bin("xor", arg(load_slot(0, 0)), konst(1)) },
            ],
            outs: vec![load_slot(0, 0), 0x401],
        };

        // SHOWCASE 7 (v2.33) — the FULL 64-bit dead-overwrite: the same
        // marquee at elem_bits=64 — the complete wide-lane envelope (8
        // byte stores per element, the three-bit slot space). This is
        // the e2e hash-fold shape, pinned in the selftest.
        let p_wide64 = Pipeline {
            name: "wide64-dead-overwrite".into(),
            n_args: 2,
            elem_bits: 64,
            stmts: vec![
                Stmt::Store { buf: 0, idx: 0, val: bin("mul", arg(0), konst(31)) },
                Stmt::Store { buf: 0, idx: 0, val: bin("add", bin("mul", arg(0), konst(31)), arg(1)) },
                Stmt::Let { dst: 0x501, val: bin("xor", arg(load_slot(0, 0)), konst(1)) },
            ],
            outs: vec![load_slot(0, 0), 0x501],
        };

        // SHOWCASE 8 (v2.34) — the Horner-split chain (CLOSE shape 2):
        // each link is a Mul-Let followed by an Add-Let (the way real
        // unrolled loops lower — the mul and the accumulate land as two
        // IR instructions). The v2.33 matcher refused this shape; the
        // v2.34 split matcher fuses each (Mul, Add) pair into one link
        // (R=3, c=5) and closes 4 links to head·81 + 200.
        let p_horner = Pipeline {
            name: "horner-split".into(),
            n_args: 2,
            elem_bits: 64,
            stmts: vec![
                Stmt::Let { dst: 0x600, val: arg(0) },
                Stmt::Let { dst: 0x601, val: bin("mul", arg(0x600), konst(3)) },
                Stmt::Let { dst: 0x602, val: bin("add", arg(0x601), konst(5)) },
                Stmt::Let { dst: 0x603, val: bin("mul", arg(0x602), konst(3)) },
                Stmt::Let { dst: 0x604, val: bin("add", arg(0x603), konst(5)) },
                Stmt::Let { dst: 0x605, val: bin("mul", arg(0x604), konst(3)) },
                Stmt::Let { dst: 0x606, val: bin("add", arg(0x605), konst(5)) },
                Stmt::Let { dst: 0x607, val: bin("mul", arg(0x606), konst(3)) },
                Stmt::Let { dst: 0x608, val: bin("add", arg(0x607), konst(5)) },
                Stmt::Let { dst: 0x609, val: bin("xor", arg(0x608), arg(1)) },
            ],
            outs: vec![0x609],
        };

        let job_lift = Job {
            version: 1,
            // v2.34 — 100ms covered 7 showcases; the 8th (horner) landed
            // past the shared budget break and never ran (the gates
            // caught it — the budget is real). 500ms fits all 8.
            budget_ms: 500,
            rules: vec![],
            blocks: vec![],
            pipelines: vec![
                p_filter_sum.clone(),
                p_table.clone(),
                p_escape.clone(),
                p_dead.clone(),
                p_chain.clone(),
                p_wide.clone(),
                p_wide64.clone(),
                p_horner.clone(),
            ],
        };
        let out_lift = engine::run_job(&job_lift);

        let lp_total = out_lift.stats.lift_pipelines;
        let lp_fired = out_lift.stats.lift_fired;
        let lp_stores_b = out_lift.stats.lift_stores_before;
        let lp_stores_a = out_lift.stats.lift_stores_after;
        let lp_checks = out_lift.stats.lift_checks;

        // GATE 1 — the pipeline ran through run_job (integration)
        check(
            lp_total == 8,
            "v2.31 lift: run_job accepted 8 pipelines (the lift plane is INSIDE the job pipeline)",
            &mut failures,
        );
        // GATE 2 — strategies fired
        check(
            lp_fired >= 2,
            "v2.31 lift: ≥2 strategy steps fired (fuse/pack/switch across the showcases)",
            &mut failures,
        );
        // GATE 3 — stores DROPPED (deforestation is real)
        check(
            lp_stores_a < lp_stores_b,
            "v2.31 lift: stores erased (the temporary array died — deforestation with a ledger)",
            &mut failures,
        );
        // GATE 4 — every accepted pipeline verified (dual gates)
        check(
            out_lift
                .pipelines
                .iter()
                .all(|pr| pr.fired.is_empty() || pr.verified),
            "v2.31 lift: every fired pipeline is dual-gate verified (interp + circuit)",
            &mut failures,
        );
        // GATE 5 — the escaping pipeline did NOT fuse (soundness: the
        // temp is observable through the plane — the rewrite must refuse)
        let esc = out_lift.pipelines.iter().find(|pr| pr.name == "escaping-temp");
        check(
            esc.map(|pr| !pr.fired.iter().any(|f| *f == "fuse")).unwrap_or(false),
            "v2.31 lift: the escaping temp REFUSES to fuse (soundness over greed)",
            &mut failures,
        );
        // GATE 6 — the filter-sum showcase: zero stores survive AND the
        // out term still computes the popcount (feed-back materialized)
        let fs = out_lift.pipelines.iter().find(|pr| pr.name == "filter-sum");
        let fs_ok = match fs {
            Some(pr) => {
                let stores_gone = pr.after.stores == 0;
                let term_ok = omniopt_soul::lift::out_term_of(&pr.best, 0x200).is_some();
                stores_gone && term_ok
            }
            None => false,
        };
        check(
            fs_ok,
            "v2.31 lift: filter-sum collapses to a ZERO-store pure term (the marquee pipeline)",
            &mut failures,
        );
        // GATE 7 — the synthetic-block feed-back: accepted pipelines
        // appear as lift:* block results the bridge can plant
        let lp_synth_roots = out_lift
            .blocks
            .iter()
            .filter(|b| b.function.starts_with("lift:"))
            .map(|b| b.roots.len() as u32)
            .sum::<u32>();
        check(
            lp_synth_roots >= 1,
            "v2.31 lift: verified winners feed back as synthetic block roots (one engine, one plane)",
            &mut failures,
        );
        // GATE 8 — the winner still matches the ORIGINAL semantics on a
        // fresh battery (spot-check through the interpreter)
        let mut lp_ok = true;
        let mut rng_l = omniopt_soul::oracle::SplitMix64(0x31EE_5117);
        if let Some(pr) = fs {
            let orig = &job_lift.pipelines[0];
            for _ in 0..64 {
                let t = vec![rng_l.next(), rng_l.next()];
                let a = omniopt_soul::lift::interp_observables(orig, &t);
                let b = omniopt_soul::lift::interp_observables(&pr.best, &t);
                if a != b {
                    lp_ok = false;
                    break;
                }
            }
        }
        check(
            lp_ok,
            "v2.31 lift: the accepted filter-sum winner ≡ the original on 64 fresh tuples",
            &mut failures,
        );

        // ---------------- v2.32 — STRATEGY 5 (GENESIS) -----------------
        // GATE 9 — the dead-overwrite showcase: the genesis circuit-
        // plane axiom fired where NO syntactic rule could (the element
        // escapes; only wire-equality on the lowered circuit proves the
        // first store dead)
        let dead = out_lift.pipelines.iter().find(|pr| pr.name == "dead-overwrite");
        let ge_fired = dead
            .map(|pr| pr.fired.iter().any(|f| *f == "genesis"))
            .unwrap_or(false);
        check(
            ge_fired,
            "v2.32 genesis: the dead-overwrite store PROVEN dead on the circuit plane (strategy 5 fires where fuse cannot)",
            &mut failures,
        );
        // GATE 10 — the projection deleted exactly the dead store and
        // the result is dual-gate verified
        let ge_verified = dead.map(|pr| pr.verified).unwrap_or(false);
        let ge_stores = dead.map(|pr| (pr.before.stores, pr.after.stores)).unwrap_or((0, 0));
        check(
            ge_verified && ge_stores == (2, 1),
            "v2.32 genesis: 2→1 stores, dual-gate verified (the McCarthy proof projected to the IR)",
            &mut failures,
        );
        // GATE 11 — the projected winner ≡ the original on 64 fresh
        // tuples (the selftest's own battery, independent of the gates)
        let mut ge_ok = true;
        let mut rng_g = omniopt_soul::oracle::SplitMix64(0x0E5E5_5117);
        if let Some(pr) = dead {
            for _ in 0..64 {
                let t = vec![rng_g.next(), rng_g.next()];
                let a = omniopt_soul::lift::interp_observables(&p_dead, &t);
                let b = omniopt_soul::lift::interp_observables(&pr.best, &t);
                if a != b {
                    ge_ok = false;
                    break;
                }
            }
        } else {
            ge_ok = false;
        }
        check(
            ge_ok,
            "v2.32 genesis: the projected winner ≡ the original on 64 fresh tuples",
            &mut failures,
        );
        // GATE 12 — the pass-3 re-validation gate is armed and honest:
        // every rule in the output library is re-provable at its width
        // (rule_proved_on over the merged library — the same authority
        // the engine used at induction time)
        let lib_reprovable = out_lift
            .learned
            .iter()
            .all(|r| omniopt_soul::induce::rule_proved_on(r, r.width));
        check(
            lib_reprovable,
            "v2.32 engine: every output-library rule re-proves at its width (the pass-3 re-validation gate)",
            &mut failures,
        );

        // ---------------- v2.33 — CLOSE (the real close) ---------------
        // GATE 13 — the unrolled-chain showcase: the recurrence closer
        // folds the five-link constant-add chain into ONE Let
        let chain = out_lift.pipelines.iter().find(|pr| pr.name == "unrolled-chain");
        let close_fired = chain
            .map(|pr| pr.fired.iter().any(|f| *f == "close"))
            .unwrap_or(false);
        check(
            close_fired,
            "v2.33 close: the unrolled arithmetic chain folds to one Let (recurrence closing fires)",
            &mut failures,
        );
        // GATE 14 — the fold is verified AND the statement count dropped
        // (7 stmts → 3: head-let + closed-let + the xor consumer)
        let close_folds = chain
            .map(|pr| pr.verified && pr.after.atoms < pr.before.atoms && pr.best.stmts.len() < 7)
            .unwrap_or(false);
        check(
            close_folds,
            "v2.33 close: the fold is dual-gate verified and the chain is gone (atoms drop)",
            &mut failures,
        );
        // GATE 15 — the closed value ≡ the original on 64 fresh tuples
        let mut cl_ok = true;
        let mut rng_c = omniopt_soul::oracle::SplitMix64(0xC105_E511);
        if let Some(pr) = chain {
            for _ in 0..64 {
                let t = vec![rng_c.next(), rng_c.next()];
                let a = omniopt_soul::lift::interp_observables(&p_chain, &t);
                let b = omniopt_soul::lift::interp_observables(&pr.best, &t);
                if a != b {
                    cl_ok = false;
                    break;
                }
            }
        } else {
            cl_ok = false;
        }
        check(
            cl_ok,
            "v2.33 close: the folded winner ≡ the original on 64 fresh tuples",
            &mut failures,
        );

        // ---------------- v2.33 — the WIDE-ELEMENT lanes ---------------
        // GATE 16 — the 32-bit dead-overwrite: the wide pipeline LOWERS
        // (the v2.32 plane refused elem_bits > 8 outright) and genesis
        // fires — the McCarthy proof across the 4-byte store set
        let wide = out_lift.pipelines.iter().find(|pr| pr.name == "wide-dead-overwrite");
        let wide_ge = wide
            .map(|pr| pr.fired.iter().any(|f| *f == "genesis"))
            .unwrap_or(false);
        check(
            wide_ge,
            "v2.33 wide: the 32-bit element lowers and genesis proves the dead overwrite (the wide lanes)",
            &mut failures,
        );
        // GATE 17 — the wide fold: byte stores 8→4, dual-gate verified,
        // and the winner ≡ the original on 64 fresh tuples
        let mut wd_ok = wide
            .map(|pr| {
                pr.verified
                    && pr.before.stores == 8
                    && pr.after.stores == 4
            })
            .unwrap_or(false);
        if wd_ok {
            if let Some(pr) = wide {
                let mut rng_w = omniopt_soul::oracle::SplitMix64(0x0D_E5_5117);
                for _ in 0..64 {
                    let t = vec![rng_w.next(), rng_w.next()];
                    let a = omniopt_soul::lift::interp_observables(&p_wide, &t);
                    let b = omniopt_soul::lift::interp_observables(&pr.best, &t);
                    if a != b {
                        wd_ok = false;
                        break;
                    }
                }
            }
        }
        check(
            wd_ok,
            "v2.33 wide: byte stores 8→4, verified, and ≡ the original on 64 fresh tuples",
            &mut failures,
        );

        // GATE 18 — the FULL 64-bit lanes: the e2e hash-fold shape in
        // the selftest — genesis fires, 16→8 byte stores, verified
        let w64 = out_lift.pipelines.iter().find(|pr| pr.name == "wide64-dead-overwrite");
        let mut w64_ok = w64
            .map(|pr| {
                pr.fired.iter().any(|f| *f == "genesis")
                    && pr.verified
                    && pr.before.stores == 16
                    && pr.after.stores == 8
            })
            .unwrap_or(false);
        if w64_ok {
            if let Some(pr) = w64 {
                let mut rng_64 = omniopt_soul::oracle::SplitMix64(0x64_E5_5117);
                for _ in 0..64 {
                    let t = vec![rng_64.next(), rng_64.next()];
                    let a = omniopt_soul::lift::interp_observables(&p_wide64, &t);
                    let b = omniopt_soul::lift::interp_observables(&pr.best, &t);
                    if a != b {
                        w64_ok = false;
                        break;
                    }
                }
            }
        }
        check(
            w64_ok,
            "v2.33 wide64: the 64-bit hash-fold shape — genesis fires, byte stores 16→8, verified, ≡ on 64 tuples",
            &mut failures,
        );

        // ---------------- v2.34 — CLOSE SHAPE 2 (the Horner split) -----
        // GATE 19 — the split matcher fires: the Mul-then-Add links fuse
        let horner = out_lift.pipelines.iter().find(|pr| pr.name == "horner-split");
        let horner_fired = horner
            .map(|pr| pr.fired.iter().any(|f| *f == "close"))
            .unwrap_or(false);
        check(
            horner_fired,
            "v2.34 close2: the Horner-split chain folds (the shape-2 matcher lands)",
            &mut failures,
        );
        // GATE 20 — verified, 10 stmts → 3, and ≡ the original on 64
        // fresh tuples (the affine closed form head·81 + 200)
        let mut h_ok = horner
            .map(|pr| pr.verified && pr.best.stmts.len() < 10 && pr.after.atoms < pr.before.atoms)
            .unwrap_or(false);
        if h_ok {
            if let Some(pr) = horner {
                let mut rng_h = omniopt_soul::oracle::SplitMix64(0x30_B7_5117);
                for _ in 0..64 {
                    let t = vec![rng_h.next(), rng_h.next()];
                    let a = omniopt_soul::lift::interp_observables(&p_horner, &t);
                    let b = omniopt_soul::lift::interp_observables(&pr.best, &t);
                    if a != b {
                        h_ok = false;
                        break;
                    }
                }
            }
        }
        check(
            h_ok,
            "v2.34 close2: the folded winner is verified, shrunk, and ≡ the original on 64 fresh tuples",
            &mut failures,
        );

        (
            lp_total, lp_fired, lp_stores_b, lp_stores_a, lp_checks, lp_ok as u32, lp_synth_roots,
        )
    };

    println!(
        "  status={} rewrites={} chain/witness mix · oracle_checks={} induced={} cegis_cx={} tiers a/af/d/b/e/c/s={}/{}/{}/{}/{}/{}/{} · v2.17: regions={} reified={} resat={} cascade={} plateau={} uphill={} · v2.24: dedup_skips={} prefilter_kills={} · v2.25: bits fired={} tried={} verified={} · v2.26: lattice_unions={} · v2.30 genesis: mem atoms={} stores={} fires={} battery={} regs atoms={} cryst={} bridge={} · v2.31 lift: pipelines={} fired={} stores {}→{} checks={} ok={} synth_roots={} in {}ms",
        out5.status,
        out5.stats.rewrites,
        out5.stats.oracle_checks,
        out5.stats.induced,
        out5.stats.cegis_counterexamples,
        out5.stats.tier_wins.axiom,
        out5.stats.tier_wins.affine,
        out5.stats.tier_wins.divrem,
        out5.stats.tier_wins.bits,
        out5.stats.tier_wins.enumerate,
        out5.stats.tier_wins.cegis,
        out5.stats.tier_wins.stochastic,
        out5.stats.stitched_regions,
        out5.stats.reified_rules,
        out5.stats.resaturated,
        out5.stats.cascade_fired,
        out5.stats.plateau_moves,
        out5.stats.uphill_moves,
        out5.stats.dedup_skips,
        out5.stats.prefilter_kills,
        bits_gate_fired,
        bits_gate_tried,
        bits_gate_verified,
        lattice_gate_unions,
        g_mem_atoms,
        g_mem_stores,
        g_mem_fires,
        g_mem_cx,
        g_reg_atoms,
        g_cryst,
        g_bridge_ok,
        lp_total,
        lp_fired,
        lp_stores_b,
        lp_stores_a,
        lp_checks,
        lp_ok,
        lp_synth_roots,
        out5.stats.ms
    );
    if failures.is_empty() {
        println!("soul selftest: PASS");
        0
    } else {
        println!("soul selftest: FAIL ({})", failures.join("; "));
        1
    }
}

/* ------------------------------------------------------------------ */
/* v2.31 — lift debug 2: minimal interp probe                          */
/* ------------------------------------------------------------------ */

fn lift_debug2_cli() -> i32 {
    use omniopt_soul::lift::{self, Pipeline, Stmt, load_slot};
    let arg = |i: u32| omniopt_soul::job::Node::Arg { idx: i };
    let konst = |v: i64| omniopt_soul::job::Node::Const { v: v.to_string().into() };
    let bin = |op: &str, a: omniopt_soul::job::Node, b: omniopt_soul::job::Node| {
        omniopt_soul::job::bin_node(op, (a, b)).unwrap()
    };
    // t1: pure let
    let p1 = Pipeline {
        name: "t1".into(), n_args: 2, elem_bits: 1,
        stmts: vec![Stmt::Let { dst: 5, val: bin("add", arg(0), konst(1)) }],
        outs: vec![5],
    };
    println!("t1 (pure let): {:?}", lift::interp_observables(&p1, &[41, 0]));
    // t2: store + load
    let p2 = Pipeline {
        name: "t2".into(), n_args: 2, elem_bits: 1,
        stmts: vec![
            Stmt::Store { buf: 0, idx: 0, val: bin("and", arg(0), konst(1)) },
            Stmt::Let { dst: 5, val: arg(load_slot(0, 0)) },
        ],
        outs: vec![5],
    };
    println!("t2 (store+load): {:?}", lift::interp_observables(&p2, &[1, 0]));
    // t3: with filter
    let icmp_eq = |a: omniopt_soul::job::Node, b: omniopt_soul::job::Node| omniopt_soul::job::Node::Icmp {
        pred: "eq".into(), kids: std::rc::Rc::new((a, b)),
    };
    let p3 = Pipeline {
        name: "t3".into(), n_args: 2, elem_bits: 1,
        stmts: vec![
            Stmt::Store { buf: 0, idx: 0, val: bin("and", arg(0), konst(1)) },
            Stmt::Filter { dst: 7, cond: icmp_eq(arg(load_slot(0, 0)), konst(1)), keep: arg(load_slot(0, 0)) },
            Stmt::Let { dst: 5, val: arg(7) },
        ],
        outs: vec![5],
    };
    println!("t3 (store+filter): {:?}", lift::interp_observables(&p3, &[1, 0]));
    println!("t3 (arg0=0): {:?}", lift::interp_observables(&p3, &[0, 0]));
    0
}
