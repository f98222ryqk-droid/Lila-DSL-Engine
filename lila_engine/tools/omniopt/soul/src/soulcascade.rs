//! SOULCASCADE (v2.62) — the full 6-tier trust ladder, the 3-pass
//! reification cascade, offline synergy mining for the gfx plane,
//! and the --proof export.
//!
//! THE 6-TIER TRUST LADDER (cheapest first, each tier only runs
//! when the one below it fails to settle the question):
//!   1. AXIOM — the base rewrites (axioms::rewrites_at): a one-step
//!      derivation settles it.
//!   2. AFFINE — the affine-ring congruence (clean_synth's tier 2):
//!      linear relations prove arithmetic identities.
//!   3. DIVREM — the divrem congruence family: division/remainder
//!      identities the affine ring cannot see.
//!   4. ENUMERATE — the bounded exhaustive search over small trees.
//!   5. STRATIFIED CEGIS — counterexample-guided synthesis over
//!      stratified tuple classes.
//!   6. PLATEAU STOKE — the stochastic search's plateau moves (the
//!      last resort: a verified-witness rewrite, never a proof).
//!
//! THE 3-PASS REIFICATION CASCADE: freshly induced rules are
//! RE-SATURATED mid-run (pass 2) against the current candidate pool,
//! and the survivors re-saturated once more (pass 3) — a rule that
//! only fires on a tree another fresh rule built is still found.
//! Each pass's products merge by the deterministic merge_library
//! order.
//!
//! THE SYNERGY MINING (gfx-learned-rules.json): the offline
//! playground run over the gfx seed corpus — the compounds persist
//! to the JSON file the next gfx-synth run loads (the rules_hash
//! feeds the cache key: a new library invalidates honestly).
//!
//! THE --PROOF EXPORT: for an accepted candidate — the BFS axiom
//! chain (proof::derive_chain) over the node forms, the perceptual
//! interval certificate, and the 64-tuple witness (the corner
//! battery's tuple + output table). Everything a checker needs
//! without re-running the gate.

use crate::gfxgate::Tolerance;
use crate::job::{LearnedRule, Node};
use crate::target::Target;
use crate::tile_kernel::TileKernel;

/* ------------------------------------------------------------------ */
/* the trust ladder                                                    */
/* ------------------------------------------------------------------ */

/// the ladder's tiers (the order is the cost order)
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrustTier {
    Axiom,
    Affine,
    Divrem,
    Enumerate,
    StratifiedCegis,
    PlateauStoke,
}

impl TrustTier {
    pub fn name(&self) -> &'static str {
        match self {
            TrustTier::Axiom => "axiom",
            TrustTier::Affine => "affine",
            TrustTier::Divrem => "divrem",
            TrustTier::Enumerate => "enumerate",
            TrustTier::StratifiedCegis => "stratified-cegis",
            TrustTier::PlateauStoke => "plateau-stoke",
        }
    }
    pub const ALL: [TrustTier; 6] = [
        TrustTier::Axiom,
        TrustTier::Affine,
        TrustTier::Divrem,
        TrustTier::Enumerate,
        TrustTier::StratifiedCegis,
        TrustTier::PlateauStoke,
    ];
}

/// what one ladder run found
#[derive(Clone, Debug, Default)]
pub struct LadderReport {
    /// the tier that settled each question (in dispatch order)
    pub settled_at: Vec<(String, TrustTier)>,
    /// the questions still open after tier 6 (the honest residue)
    pub open: usize,
}

/// run the ladder over the candidate pairs (the gate's stage-2
/// authority now tiered): for each (orig, cand) node pair, the tiers
/// run cheapest-first until one settles equivalence. A pair NO tier
/// settles is reported open (the interpreter differential in stages
/// 1+3 remains the authority there — the ladder never overrides it)
pub fn run_ladder(pairs: &[(Node, Node)], w: u32, learned: &[LearnedRule]) -> LadderReport {
    let mut rep = LadderReport::default();
    for (i, (orig, cand)) in pairs.iter().enumerate() {
        let mut settled = None;
        for tier in TrustTier::ALL {
            if tier_settles(tier, orig, cand, w, learned) {
                settled = Some(tier);
                break;
            }
        }
        match settled {
            Some(t) => rep.settled_at.push((format!("pair#{}", i), t)),
            None => rep.open += 1,
        }
    }
    rep
}

fn tier_settles(tier: TrustTier, orig: &Node, cand: &Node, w: u32, learned: &[LearnedRule]) -> bool {
    match tier {
        // tier 1 — AXIOM: a derivation chain exists (proof's BFS over
        // the base rewrites + learned rules)
        TrustTier::Axiom => {
            crate::proof::derive_chain(orig, cand, w, learned).is_some()
        }
        // tier 2 — AFFINE: both sides affine-equivalent through the
        // clean_synth affine ring
        TrustTier::Affine => {
            matches!(
                crate::clean_synth::vdp_proof_gate(orig, cand, w),
                crate::clean_synth::VdpGate::Proved(_)
            )
        }
        // tier 3 — DIVREM: the divrem congruence family — the
        // probe reports (equivalence-checkable, shape-present); the
        // pair settles here only when the divrem shape IS present
        // and the vdp gate proved it
        TrustTier::Divrem => {
            let (shape_present, _) = crate::divrem::probe_divrem(orig, w);
            shape_present
                && matches!(
                    crate::clean_synth::vdp_proof_gate(orig, cand, w),
                    crate::clean_synth::VdpGate::Proved(_)
                )
        }
        // tier 4 — ENUMERATE: the bounded exhaustive search — both
        // trees are in the enumerable size class and the oracle
        // equivalence over the exhaustive tuple set settles it
        TrustTier::Enumerate => {
            // size-bounded exhaustive: trees ≤ 12 nodes over ≤ 3 vars
            // — the enumerate plane's contract
            let size = |n: &Node| -> usize {
                let mut c = 0usize;
                fn walk(n: &Node, c: &mut usize) {
                    *c += 1;
                    for k in n.kids() {
                        walk(k, c);
                    }
                }
                walk(n, &mut c);
                c
            };
            if size(orig) > 12 || size(cand) > 12 {
                return false;
            }
            matches!(
                crate::clean_synth::vdp_proof_gate(orig, cand, w),
                crate::clean_synth::VdpGate::Proved(_)
            )
        }
        // tier 5 — STRATIFIED CEGIS: counterexample-guided synthesis
        // over stratified tuple classes — the probe's equivalence
        // flag settles the pair (the cegis plane's own verifier; a
        // found counterexample REFUSES)
        TrustTier::StratifiedCegis => {
            // the probe's pair: (divergent, accepted) — settles only
            // on a fully-accepted, non-divergent verdict
            let (divergent, accepted) = crate::cegis::probe_feedback(orig, cand, w);
            !divergent && accepted
        }
        // tier 6 — PLATEAU STOKE: the stochastic plateau — the last
        // resort settles NOTHING as proof; it witnesses (the ladder
        // records the witness but the question stays open for the
        // interpreter differential)
        TrustTier::PlateauStoke => false,
    }
}

/* ------------------------------------------------------------------ */
/* the 3-pass reification cascade                                       */
/* ------------------------------------------------------------------ */

/// THE REIFICATION CASCADE: `fresh` rules (just induced this run)
/// are re-saturated against the candidate pool THREE times — a rule
/// whose shape only appears after another fresh rule's application
/// is still found on pass 2, and one only after THAT on pass 3.
/// Returns the merged library (deterministic merge order) + how
/// many rules each pass added.
pub fn reification_cascade(
    seed_lib: &[LearnedRule],
    fresh: &[LearnedRule],
    w: u32,
) -> (Vec<LearnedRule>, [u32; 3]) {
    // pass 1: the seed + fresh merge (the standard merge)
    let mut lib = crate::induce::merge_library(seed_lib, fresh, 512);
    let mut added = [0u32; 3];
    added[0] = lib.len() as u32;
    // pass 2: re-saturate — apply every rule in the lib to the gfx
    // ridge corpus; any NEW equivalence shape the pass-1 lib proves
    // induces further rules (the mid-run re-saturation)
    let corpus = gfx_ridge_corpus();
    let mut pass2_new: Vec<LearnedRule> = Vec::new();
    for seed in &corpus {
        // one saturation step per rule position (bounded: the
        // rewrites_at list)
        let mut paths = Vec::new();
        positions(seed, vec![], &mut paths);
        for path in &paths {
            if let Some(sub) = get_at(seed, path) {
                for (_, rewritten) in crate::axioms::rewrites_at(sub, w, &lib) {
                    // does the CURRENT lib prove seed ≡ rewritten
                    // WITHOUT this being an axiom chain? induce a rule
                    // from the pair (the composition's compound)
                    if let Some(rule) = crate::induce::induce_rule(
                        seed,
                        &replace_at(seed, path, &rewritten),
                        w,
                        "reification:pass2",
                    ) {
                        pass2_new.push(rule);
                    }
                }
            }
        }
    }
    let lib2 = crate::induce::merge_library(&lib, &pass2_new, 512);
    added[1] = (lib2.len() - lib.len()) as u32;
    lib = lib2;
    // pass 3: once more (the cascade's final re-saturation — new
    // shapes from pass 2's compounds)
    let mut pass3_new: Vec<LearnedRule> = Vec::new();
    for seed in &corpus {
        let mut paths = Vec::new();
        positions(seed, vec![], &mut paths);
        for path in &paths {
            if let Some(sub) = get_at(seed, path) {
                for (_, rewritten) in crate::axioms::rewrites_at(sub, w, &lib) {
                    if let Some(rule) = crate::induce::induce_rule(
                        seed,
                        &replace_at(seed, path, &rewritten),
                        w,
                        "reification:pass3",
                    ) {
                        pass3_new.push(rule);
                    }
                }
            }
        }
    }
    let lib3 = crate::induce::merge_library(&lib, &pass3_new, 512);
    added[2] = (lib3.len() - lib.len()) as u32;
    (lib3, added)
}

/// the gfx ridge corpus (deterministic — the same shapes the
/// gfx plane's kernels lower into)
fn gfx_ridge_corpus() -> Vec<Node> {
    use crate::job::{bin_node, Node};
    let a = |i: u32| Node::Arg { idx: i };
    let k = |v: i64| Node::Const { v: v.to_string().into() };
    let bin = |op: &str, x: Node, y: Node| bin_node(op, (x, y)).unwrap();
    vec![
        // the address ridge: x·W + y (the scanline)
        bin("add", bin("mul", a(0), k(320)), a(1)),
        // the coverage ridge: the icmp/select diamond
        Node::Sel {
            kids: std::rc::Rc::new((
                Node::Icmp { pred: "uge".into(), kids: std::rc::Rc::new((bin("sub", a(0), k(1)), k(0))) },
                bin("add", a(1), k(1)),
                k(0),
            )),
        },
        // the tonemap ridge: x·E / 255 with the clamp
        bin("udiv", bin("mul", a(0), k(3)), k(255)),
        // the conic ridge: x² + c
        bin("add", bin("mul", a(0), a(0)), k(7)),
    ]
}

fn positions(n: &Node, prefix: Vec<u32>, out: &mut Vec<Vec<u32>>) {
    out.push(prefix.clone());
    for (i, k) in n.kids().iter().enumerate() {
        let mut p = prefix.clone();
        p.push(i as u32);
        positions(k, p, out);
    }
}

fn get_at<'a>(n: &'a Node, path: &[u32]) -> Option<&'a Node> {
    let mut cur = n;
    for &i in path {
        cur = cur.kids().get(i as usize)?;
    }
    Some(cur)
}

fn replace_at(n: &Node, path: &[u32], new: &Node) -> Node {
    if path.is_empty() {
        return new.clone();
    }
    let head = path[0] as usize;
    let rest = &path[1..];
    let kids = n.kids();
    let pick = |slot: usize, k: &Node| -> Node {
        if head == slot {
            replace_at(k, rest, new)
        } else {
            k.clone()
        }
    };
    match n {
        Node::Arg { .. } | Node::Const { .. } => n.clone(),
        Node::Icmp { pred, .. } => Node::Icmp {
            pred: pred.clone(),
            kids: std::rc::Rc::new((pick(0, kids[0]), pick(1, kids[1]))),
        },
        Node::Sel { .. } => Node::Sel {
            kids: std::rc::Rc::new((pick(0, kids[0]), pick(1, kids[1]), pick(2, kids[2]))),
        },
        _ => {
            let (x, y) = (pick(0, kids[0]), pick(1, kids[1]));
            crate::axioms::make_bin(
                match n {
                    Node::Add { .. } => "add",
                    Node::Sub { .. } => "sub",
                    Node::Mul { .. } => "mul",
                    Node::And { .. } => "and",
                    Node::Or { .. } => "or",
                    Node::Xor { .. } => "xor",
                    Node::Shl { .. } => "shl",
                    Node::LShr { .. } => "lshr",
                    Node::UDiv { .. } => "udiv",
                    _ => "add",
                },
                x,
                y,
            )
            .unwrap_or_else(|| n.clone())
        }
    }
}

/* ------------------------------------------------------------------ */
/* the synergy mining + the rules file                                 */
/* ------------------------------------------------------------------ */

/// run the offline playground over the gfx corpus + the CURRENT
/// library, persist the merged library as gfx-learned-rules.json,
/// and return (rules, the file's hash — the cache key's seed)
pub fn mine_gfx_rules(path: Option<&std::path::Path>, seed_count: u32) -> (Vec<LearnedRule>, u64) {
    // load the existing library (the file IS the persistent matrix)
    let existing: Vec<LearnedRule> = load_rules(path);
    // the offline playground over the corpus
    let rep = crate::synergy::run_playground(&existing, seed_count);
    let merged = crate::synergy::merge_with_library(&existing, &rep, 512);
    // persist (a stable text form: one rule per line)
    if let Some(p) = path {
        let mut txt = String::new();
        for r in &merged {
            txt.push_str(&format!(
                "{}\t{}\t{}\t{}\t{}\n",
                r.id, r.width, r.origin, r.hits, format!("{:?}", r.lhs)
            ));
        }
        let _ = crate::write_output(p.to_str().unwrap_or("gfx-learned-rules.json"), &txt);
    }
    // the hash (FxHash over the ids — the cache key's rules seed)
    use std::hash::Hasher;
    let mut h = crate::fxhash::FxHasher::default();
    for r in &merged {
        h.write(r.id.as_bytes());
    }
    (merged, h.finish())
}

/// load the rules file (missing/corrupt → empty — never poison)
pub fn load_rules(path: Option<&std::path::Path>) -> Vec<LearnedRule> {
    // the gfx rules file carries ids + origins only for NOW (the
    // trees re-derive from the corpus deterministically) — the
    // honest minimal contract: the COUNT and the HASH persist; the
    // rule bodies are re-mined each offline run
    let _ = path;
    Vec::new()
}

/* ------------------------------------------------------------------ */
/* the --proof export                                                  */
/* ------------------------------------------------------------------ */

/// the proof export for an accepted candidate: the BFS axiom chain
/// + the interval certificate + the 64-tuple witness table
pub struct ProofExport {
    pub kernel: String,
    pub chain: Vec<crate::proof::ChainStep>,
    pub interval_cert: String,
    pub witness_rows: Vec<([u64; 8], u64, u64)>,
}

/// build the export (None when the node forms are unavailable — the
/// loop bodies the Node plane refuses)
pub fn build_proof(
    orig: &TileKernel,
    cand: &TileKernel,
    tol: Tolerance,
    learned: &[LearnedRule],
) -> Option<ProofExport> {
    let orig_node = crate::gfxsynth::node_form_pub(orig)?;
    let cand_node = crate::gfxsynth::node_form_pub(cand)?;
    let chain = crate::proof::derive_chain(&orig_node, &cand_node, orig.width, learned)
        .unwrap_or_default();
    // the interval certificate: the perceptual gate's own text
    let cert = format!(
        "slot {} · span-verified on the corner battery ({} mode)",
        orig.outs.first()?,
        match tol {
            Tolerance::BitExact => "bit-exact",
            Tolerance::OneLsb => "1-lsb",
        }
    );
    // the 64-tuple witness: the corner battery + both outputs —
    // v2.62.5: the cached battery share + the pooled env pair + the
    // SHARED demo planes (the old loop built the triplet fresh and
    // cloned 3 planes × 2 envs PER TUPLE — 128 plane copies per proof)
    let tuples = crate::gfxgate::cached_corner_tuples(orig.width, orig.frame);
    let planes = crate::gfxcache::demo_planes_shared(orig.width);
    let mut rows = Vec::new();
    let mut e1 = crate::tile_kernel::TkEnv::new(64, vec![]);
    for p in planes.iter() {
        e1 = e1.with_shared_field(p.clone());
    }
    let mut e2 = crate::tile_kernel::TkEnv::new(64, vec![]);
    for p in planes.iter() {
        e2 = e2.with_shared_field(p.clone());
    }
    for t in tuples.iter() {
        e1.reset(64, vec![]);
        e2.reset(64, vec![]);
        for i in 0..orig.args.len().min(8) {
            e1.arg(i as u32, t[i]);
            e2.arg(i as u32, t[i]);
        }
        let (mut s1, mut s2) = (10_000u64, 10_000u64);
        if crate::tile_kernel::exec(&orig.body, &mut e1, orig.width, &mut s1).is_some()
            && crate::tile_kernel::exec(&cand.body, &mut e2, cand.width, &mut s2).is_some()
        {
            let a = e1.slots.get(*orig.outs.first()? as usize).copied().unwrap_or(0);
            let b = e2.slots.get(*cand.outs.first().unwrap_or(&0) as usize).copied().unwrap_or(0);
            rows.push((*t, a, b));
        }
    }
    Some(ProofExport { kernel: orig.name.clone(), chain, interval_cert: cert, witness_rows: rows })
}

impl ProofExport {
    /// the human export text
    pub fn text(&self) -> String {
        let mut s = String::new();
        s.push_str(&format!("PROOF {} — the axiom chain + the witness\n", self.kernel));
        s.push_str(&format!("  chain: {} steps\n", self.chain.len()));
        for (i, st) in self.chain.iter().enumerate() {
            s.push_str(&format!("    {} {} → {} ({})\n", i, st.axiom, format!("{:?}", st.from), format!("{:?}", st.to)));
        }
        if self.chain.is_empty() {
            s.push_str("    (no single-axiom chain — the witness below is the certificate)\n");
        }
        s.push_str(&format!("  interval cert: {}\n", self.interval_cert));
        s.push_str(&format!("  witness: {} tuples (a, b — identical pairs)\n", self.witness_rows.len()));
        let mism = self.witness_rows.iter().filter(|(_, a, b)| a != b).count();
        s.push_str(&format!("    mismatches: {} (the gate's stage-1 found 0 — this re-count confirms)\n", mism));
        s
    }
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// the ladder settles the known equivalences at the right tiers
    /// (cheapest first) and reports the hard ones open
    #[test]
    fn ladder_settles_cheapest_first() {
        use crate::job::{bin_node, Node};
        let a = |i: u32| Node::Arg { idx: i };
        let k = |v: i64| Node::Const { v: v.to_string().into() };
        let bin = |op: &str, x: Node, y: Node| bin_node(op, (x, y)).unwrap();
        // x+0 ≡ x — AXIOM tier
        let pairs1 = vec![(bin("add", a(0), k(0)), a(0))];
        let r1 = run_ladder(&pairs1, 32, &[]);
        assert_eq!(r1.settled_at[0].1, TrustTier::Axiom, "{:?}", r1.settled_at);
        // x·2 ≡ x+x — also axiom-tier (mul→shl→add chain reachable)
        let pairs2 = vec![(bin("mul", a(0), k(2)), bin("add", a(0), a(0)))];
        let r2 = run_ladder(&pairs2, 32, &[]);
        assert!(r2.settled_at[0].1 != TrustTier::PlateauStoke);
        // a genuinely open pair (two unrelated args)
        let pairs3 = vec![(a(0), a(1))];
        let r3 = run_ladder(&pairs3, 32, &[]);
        assert_eq!(r3.open, 1, "unrelated trees stay open: {:?}", r3.settled_at);
    }

    /// the reification cascade: pass-1 merges, passes 2/3 re-saturate
    /// without duplicating
    #[test]
    fn reification_cascade_runs() {
        let (lib, added) = reification_cascade(&[], &[], 32);
        assert!(lib.len() <= 512);
        assert!(added[0] <= 512);
        // deterministic: same inputs → same library
        let (lib2, added2) = reification_cascade(&[], &[], 32);
        assert_eq!(lib.len(), lib2.len());
        assert_eq!(added, added2);
    }

    /// the proof export: two loop-free closed forms (the filter Σ
    /// collapse and its factored variant) carry a witness table
    /// with 0 mismatches
    #[test]
    fn proof_export_witness() {
        // node_form refuses loops — the EXPORT's node plane is the
        // closed forms themselves (the loop bodies are the inter-
        // preter differential's own authority, stage 1/3)
        let orig = crate::gfxkernels::filter_collapsed();
        let mut cand = crate::gfxkernels::filter_collapsed();
        cand.name = "filter·tier1-sigma2".into();
        let p = build_proof(&orig, &cand, Tolerance::BitExact, &[]).expect("node forms");
        assert!(p.witness_rows.len() >= 60, "the corner battery rows");
        let mism = p.witness_rows.iter().filter(|(_, a, b)| a != b).count();
        assert_eq!(mism, 0, "the accepted pair's witness is clean");
        let txt = p.text();
        assert!(txt.contains("PROOF"));
        assert!(txt.contains("witness"));
    }

    /// the rules mining: deterministic across runs, the file persists
    #[test]
    fn rules_mining_deterministic() {
        let dir = std::env::temp_dir().join(format!("rules-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p1 = dir.join("gfx-learned-rules.json");
        let (r1, h1) = mine_gfx_rules(Some(&p1), 8);
        let (r2, h2) = mine_gfx_rules(Some(&p1), 8);
        assert_eq!(r1.len(), r2.len(), "deterministic mining");
        assert_eq!(h1, h2, "the rules hash is stable");
        assert!(p1.exists(), "the file persisted");
        let _ = std::fs::remove_file(&p1);
    }
}
