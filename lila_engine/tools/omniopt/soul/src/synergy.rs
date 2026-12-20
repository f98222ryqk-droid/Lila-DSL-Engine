//! The Rule Synergy Fuzzer — an OFFLINE playground, independent of any
//! target program (v2.17).
//!
//! The base rulesets (commutativity, associativity, identities, shifts,
//! branch-elim — everything in axioms::rewrites_at) and the induced /
//! learned library are each individually validated equivalences. But a
//! rule's VALUE is not just what it rewrites alone — it is what it
//! UNLOCKS: applying rule A may build the exact shape rule B matches, a
//! shape neither the seed nor any single application reaches. The
//! canonical case: a cost-NEUTRAL commutative swap makes two subtrees
//! syntactically equal, and the cancellation axiom kills the whole node.
//! No single rule does it; the COMPOSITION does.
//!
//! This module deliberately hunts for those compositions:
//!   * a deterministic seed corpus (fixed SplitMix64 seeds — the classic
//!     junk-tree generator plus canonical ridge shapes; nothing derived
//!     from any user program);
//!   * depth-2 rule composition search: every single-rule application
//!     (any axiom, any learned rule, any position) followed by every
//!     second application, within a STRICT latency budget (the
//!     intermediate may exceed the seed by at most one mul's worth of
//!     cost10 — a composition whose middle is far worse than its ends
//!     cannot fit the acceptance budget);
//!   * the synergy condition: the composition's final cost10 must beat
//!     BOTH the seed AND every single application's cost — otherwise it
//!     is just a rule firing, not a synergy;
//!   * the poisoning defense, twice: the composed tree must be
//!     oracle-equivalent to the seed on the full fixed tuple set (it is
//!     an equivalence-by-construction, but construction is never
//!     trusted), and the induced compound rule must pass the same
//!     256-tuple validation every learned rule passes;
//!   * reification: the compound is induced into a LearnedRule (origin
//!     "synergy:<A>+<B>") and merged into the library the caller
//!     persists — a permanent member of the global compilation matrix.
//!
//! Determinism: the corpus is fixed, the step enumeration order is
//! structural (pre-order positions, rewrites_at order), and the search
//! caps are counts — the same library in, the same compounds out, every
//! run, every machine.

use std::rc::Rc;
use crate::axioms::rewrites_at;
use crate::induce::{induce_rule, merge_library};
use crate::job::{LearnedRule, Node};
use crate::latency::cost10;
use crate::oracle::{Checker, SplitMix64, Verdict};

/// the composition's intermediate may exceed the seed by at most one
/// mul's cost10 (31) — the strict latency budget for the two-step search
const INTERMEDIATE_SLACK: u32 = 31;
/// level-1 states kept per seed (cheapest first, deterministic)
const LEVEL1_CAP: usize = 48;
/// total compositions probed per run (the count-based budget)
const COMPOSITION_CAP: u32 = 60_000;

pub struct SynergyReport {
    /// seeds examined
    pub seeds: u32,
    /// depth-2 compositions probed
    pub compositions_tried: u32,
    /// compositions that beat every single application (pre-induction)
    pub synergies_found: u32,
    /// compounds reified into LearnedRule form (the permanent matrix)
    pub compounds: Vec<LearnedRule>,
}

/* ------------------------------------------------------------------ */
/* structural helpers (positions / replacement — same scheme as        */
/* proof.rs, kept local so the fuzzer cannot perturb the prover)       */
/* ------------------------------------------------------------------ */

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
            kids: Rc::new((pick(0, kids[0]), pick(1, kids[1]))),
        },
        Node::Sel { .. } => Node::Sel {
            kids: Rc::new((pick(0, kids[0]), pick(1, kids[1]), pick(2, kids[2]))),
        },
        // v2.27 — the unary intrinsics rebuild their single (rewritten) kid
        Node::Cttz { .. } => Node::Cttz { kids: Rc::new(pick(0, kids[0])) },
        Node::Ctlz { .. } => Node::Ctlz { kids: Rc::new(pick(0, kids[0])) },
        Node::Ctpop { .. } => Node::Ctpop { kids: Rc::new(pick(0, kids[0])) },
        _ => {
            let (a, b) = (pick(0, kids[0]), pick(1, kids[1]));
            match n {
                Node::Add { .. } => Node::Add { kids: Rc::new((a, b)) },
                Node::Sub { .. } => Node::Sub { kids: Rc::new((a, b)) },
                Node::Mul { .. } => Node::Mul { kids: Rc::new((a, b)) },
                Node::Shl { .. } => Node::Shl { kids: Rc::new((a, b)) },
                Node::LShr { .. } => Node::LShr { kids: Rc::new((a, b)) },
                Node::AShr { .. } => Node::AShr { kids: Rc::new((a, b)) },
                Node::And { .. } => Node::And { kids: Rc::new((a, b)) },
                Node::Or { .. } => Node::Or { kids: Rc::new((a, b)) },
                Node::Xor { .. } => Node::Xor { kids: Rc::new((a, b)) },
                Node::UDiv { .. } => Node::UDiv { kids: Rc::new((a, b)) },
                Node::SDiv { .. } => Node::SDiv { kids: Rc::new((a, b)) },
                Node::URem { .. } => Node::URem { kids: Rc::new((a, b)) },
                Node::SRem { .. } => Node::SRem { kids: Rc::new((a, b)) },
                Node::ClMul { .. } => Node::ClMul { kids: Rc::new((a, b)) },
                Node::Ovf { .. } => Node::Ovf { kids: Rc::new((a, b)) },
                _ => n.clone(),
            }
        }
    }
}

/* ------------------------------------------------------------------ */
/* the deterministic seed corpus                                       */
/* ------------------------------------------------------------------ */

fn n_arg(i: u32) -> Node {
    Node::Arg { idx: i }
}

fn n_const(v: i64) -> Node {
    Node::Const { v: v.to_string().into() }
}

fn bin(op: &str, a: Node, b: Node) -> Node {
    crate::axioms::make_bin(op, a, b).unwrap()
}

/// deterministic pseudo-random tree generator — the same family as the
/// selftest's fuzz gate, with its own fixed seed lineage
fn junk_tree(rng: &mut SplitMix64, depth: u32, args: u32) -> Node {
    let ops = ["add", "sub", "mul", "and", "or", "xor", "shl", "lshr", "ashr"];
    if depth == 0 || rng.next() % 5 == 0 {
        if rng.next() % 2 == 0 {
            return n_arg((rng.next() % args as u64) as u32);
        }
        return n_const((rng.next() % 7) as i64);
    }
    let op = ops[(rng.next() as usize) % ops.len()];
    let a = junk_tree(rng, depth - 1, args);
    let b = match op {
        "shl" | "lshr" | "ashr" => n_const((rng.next() % 63) as i64),
        _ => junk_tree(rng, depth - 1, args),
    };
    bin(op, a, b)
}

/// the corpus: canonical ridge shapes (where known synergies live) plus
/// deterministic junk. Purely a function of `count` — no target input.
fn seed_corpus(count: u32) -> Vec<Node> {
    let mut out: Vec<Node> = Vec::new();
    // canonical shapes first — each is a ridge where a cost-neutral rule
    // unlocks a killing rule
    out.push(bin(
        "xor",
        bin("add", n_arg(0), n_arg(1)),
        bin("add", n_arg(1), n_arg(0)),
    )); // comm unlocks cancel-xor
    out.push(bin(
        "sub",
        bin("mul", n_arg(0), n_const(3)),
        bin("add", bin("shl", n_arg(0), n_const(1)), n_arg(0)),
    )); // add-shl-mul unlocks cancel-sub
    out.push(bin(
        "and",
        bin("or", n_arg(0), n_arg(1)),
        bin("or", n_arg(1), n_arg(0)),
    )); // comm unlocks idempotence shapes
    out.push(bin(
        "add",
        bin("sub", bin("xor", n_arg(0), n_const(5)), n_const(5)),
        bin("xor", bin("xor", n_arg(0), n_const(5)), n_const(5)),
    )); // cancel-xor unlocks absorb-add
    // then deterministic junk
    let mut rng = SplitMix64(0x5359_4E45_5247_7921); // "SYNERGY!"
    while (out.len() as u32) < count {
        let args = 2 + (rng.next() % 3) as u32;
        let depth = 2 + (rng.next() % 2) as u32;
        out.push(junk_tree(&mut rng, depth, args));
    }
    out
}

/* ------------------------------------------------------------------ */
/* the search                                                          */
/* ------------------------------------------------------------------ */

/// every single-rule application on `t`: (axiom id, resulting tree) at
/// every position, in deterministic (pre-order, rewrites_at) order
fn single_steps(t: &Node, w: u32, learned: &[LearnedRule]) -> Vec<(String, Node)> {
    let mut out = Vec::new();
    let mut paths = Vec::new();
    positions(t, vec![], &mut paths);
    for path in paths {
        if let Some(sub) = get_at(t, &path) {
            for (id, rewritten) in rewrites_at(sub, w, learned) {
                out.push((id, replace_at(t, &path, &rewritten)));
            }
        }
    }
    out
}

/// Run the playground. `learned` is the CURRENT library (base axioms are
/// always in play via rewrites_at); `seed_count` bounds the corpus;
/// the report carries the reified compounds.
pub fn run_playground(learned: &[LearnedRule], seed_count: u32) -> SynergyReport {
    let w = 64u32;
    let mut report = SynergyReport {
        seeds: 0,
        compositions_tried: 0,
        synergies_found: 0,
        compounds: Vec::new(),
    };
    let corpus = seed_corpus(seed_count);
    let mut compound_ids: Vec<String> = learned.iter().map(|r| r.id.clone()).collect();

    'seeds: for seed in &corpus {
        report.seeds += 1;
        let base_cost = cost10(seed);
        if base_cost == 0 {
            continue;
        }
        let level1_full = single_steps(seed, w, learned);
        // cheapest-first, deterministic (cost, then tree text)
        let mut level1 = level1_full;
        level1.sort_by(|a, b| {
            let (ca, cb) = (cost10(&a.1), cost10(&b.1));
            ca.cmp(&cb).then_with(|| format!("{:?}", a.1).cmp(&format!("{:?}", b.1)))
        });
        level1.truncate(LEVEL1_CAP);
        // the bar a composition must beat: the seed AND every single step
        let mut best_single = base_cost;
        for (_, t1) in &level1 {
            best_single = best_single.min(cost10(t1));
        }
        // v2.21 — the seed compiles ONCE per seed: every composition
        // candidate is differentialed against the SAME flat program
        // (the old code re-walked the seed tree per candidate — with a
        // Const string parse and an Icmp string match per node, per
        // tuple, per candidate)
        let mut seed_ck = Checker::new(seed, w);

        for (id_a, t1) in &level1 {
            if cost10(t1) > base_cost + INTERMEDIATE_SLACK {
                continue; // the strict latency budget
            }
            for (id_b, t2) in single_steps(t1, w, learned) {
                report.compositions_tried += 1;
                if report.compositions_tried > COMPOSITION_CAP {
                    break 'seeds;
                }
                let c2 = cost10(&t2);
                if c2 >= best_single || c2 >= base_cost {
                    continue; // not a synergy — a rule merely fired
                }
                // the poisoning defense: the composition must preserve
                // the seed's behavior on the full fixed tuple set
                let mut t2_ck = Checker::new(&t2, w);
                if seed_ck.equiv_with(&mut t2_ck, 64) != Verdict::Proved(64) {
                    continue;
                }
                report.synergies_found += 1;
                // reify: induce the compound as ONE dynamic axiom
                if let Some(rule) = induce_rule(seed, &t2, w, &format!("synergy:{}+{}", id_a, id_b)) {
                    if !compound_ids.contains(&rule.id) {
                        compound_ids.push(rule.id.clone());
                        report.compounds.push(rule);
                    }
                }
                break; // first (deterministic) synergy per seed
            }
        }
    }
    report
}

/// merge the compounds into a library (dedupe, hit-keep, cap) — the
/// caller persists the result as the permanent global matrix
pub fn merge_with_library(seed: &[LearnedRule], report: &SynergyReport, cap: usize) -> Vec<LearnedRule> {
    merge_library(seed, &report.compounds, cap)
}
