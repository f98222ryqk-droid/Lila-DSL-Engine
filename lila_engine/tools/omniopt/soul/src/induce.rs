//! Phase 3 — rule induction from discovered mutations.
//!
//! Stochastic search and enumeration find SPECIFIC rewrites. Most of them
//! are instances of general patterns. `diff_to_rule` extracts the pattern:
//! the outermost divergent subtree pair (old, new) becomes a generic rule
//! by abstracting repeated non-constant subtrees into variables. The rule
//! then re-enters the system as an egglog axiom + a chain-prover step +
//! a mutation move — the next saturation starts from a stronger base.
//!
//! Safety (the poisoning defense): every induced rule is validated by the
//! oracle over 256 deterministic tuples BEFORE it may enter the library —
//! patterns that only hold for the specific block's values die here.
//! Every future application is re-checked on the concrete block, and the
//! TS prover re-validates each learned-rule proof step; the live
//! differential gate owns the final call. A rule is never trusted on the
//! strength of its origin alone.

use std::rc::Rc;
use crate::job::{LearnedRule, Node};
use crate::oracle::{equiv, hash_tree, tuple_set, Checker, Verdict, ARG_SLOTS};

/// validate a candidate rule over the fixed tuple set, with the pattern's
/// variables bound to the tuple slots (var i → env slot i). 256 checks:
/// the 64 canonical tuples × 4 argument permutations.
/// v2.21: both sides compile ONCE — the old code re-walked lhs and rhs
/// (with their Const string parses) for every one of the 256 envs.
pub fn validate_rule(lhs: &Node, rhs: &Node, w: u32) -> bool {
    let set = tuple_set();
    let perms: [[usize; ARG_SLOTS]; 4] = [
        [0, 1, 2, 3, 4, 5],
        [1, 0, 3, 2, 5, 4],
        [2, 3, 0, 1, 4, 5],
        [5, 4, 3, 2, 1, 0],
    ];
    let mut lck = Checker::new(lhs, w);
    let mut rck = Checker::new(rhs, w);
    for p in perms.iter() {
        for env in set.iter() {
            let mut perm_env = [0u64; ARG_SLOTS];
            for slot in 0..ARG_SLOTS {
                perm_env[slot] = env[p[slot]];
            }
            match (lck.eval_env(&perm_env), rck.eval_env(&perm_env)) {
                (Some(a), Some(b)) if a == b => {}
                _ => return false,
            }
        }
    }
    true
}

/// node count (leaves included) — the compactness gate
fn size(n: &Node) -> u32 {
    1 + n.kids().iter().map(|k| size(k)).sum::<u32>()
}

/// The outermost divergent pair: walk old and new in lockstep while their
/// roots agree; the first mismatch (or leaf-vs-node boundary) is the
/// rewrite region. (old, new) at that point is the pattern candidate.
fn outermost_divergence<'a>(old: &'a Node, new: &'a Node) -> (&'a Node, &'a Node) {
    if old.op_name() == new.op_name() {
        let (ok, nk) = (old.kids(), new.kids());
        if ok.len() == nk.len() && ok.len() > 0 {
            // icmp: predicates must also agree
            let preds_agree = match (old, new) {
                (Node::Icmp { pred: a, .. }, Node::Icmp { pred: b, .. }) => a == b,
                _ => true,
            };
            if preds_agree {
                for (i, (a, b)) in ok.iter().zip(nk.iter()).enumerate() {
                    if a != b {
                        let (oa, ob) = outermost_divergence(a, b);
                        // rebuild the context? No: the DIVERGENT pair is the
                        // rule's lhs/rhs — return the smallest enclosing
                        // mismatch, i.e. this child pair (already divergent)
                        let _ = (oa, ob, i);
                        return (a, b);
                    }
                }
                // all kids equal but nodes differ (impossible for trees) —
                // fall through to the pair itself
            }
        }
    }
    (old, new)
}

/// Abstract a subtree pair into a pattern pair: every DISTINCT non-Const
/// subtree of the old side that appears more than once, or is "structural"
/// (non-leaf), becomes a variable; consistent occurrences in the new side
/// reference the same variable. Constants stay constants (they are the
/// pattern's essence; a "constant-folding rule" with a wrong constant is
/// exactly what validation rejects).
fn abstract_pair(old: &Node, new: &Node) -> Option<(Node, Node)> {
    // collect distinct non-Const subtrees of `old` (bottom-up, smallest
    // first) that are worth abstracting: repeated ones, plus any node ≥
    // 2 levels deep (structural generality)
    fn collect(n: &Node, seen: &mut Vec<Node>) {
        if matches!(n, Node::Const { .. }) {
            return;
        }
        if !seen.contains(n) {
            seen.push(n.clone());
        }
        for k in n.kids() {
            collect(k, seen);
        }
    }
    let mut subs: Vec<Node> = Vec::new();
    collect(old, &mut subs);
    // only subtrees that REPEAT, or the whole old region itself, become
    // variables — one-shot deep subtrees stay literal (over-abstraction
    // produces vacuous rules: "anything → anything")
    let mut counts: std::collections::HashMap<Node, u32> = std::collections::HashMap::new();
    fn count(n: &Node, counts: &mut std::collections::HashMap<Node, u32>) {
        if matches!(n, Node::Const { .. }) {
            return;
        }
        *counts.entry(n.clone()).or_insert(0) += 1;
        for k in n.kids() {
            count(k, counts);
        }
    }
    count(old, &mut counts);
    let repeated: Vec<Node> = subs
        .iter()
        .filter(|s| *counts.get(*s).unwrap_or(&0) >= 2 && !matches!(s, Node::Arg { .. }))
        .cloned()
        .collect();

    // Variable assignment (deterministic preorder):
    //   * every distinct Arg LEAF becomes a variable — register names are
    //     free, they can be renamed without breaking the proof (Massalin);
    //   * a COMPLEX subtree becomes a variable only when it REPEATS inside
    //     the old side (over-abstraction produces vacuous rules);
    //   * constants stay literal — they are the pattern's essence.
    let mut order: Vec<Node> = Vec::new();
    fn preorder(n: &Node, repeated: &[Node], order: &mut Vec<Node>) {
        if matches!(n, Node::Const { .. }) {
            return;
        }
        if matches!(n, Node::Arg { .. }) || (repeated.contains(n) && !order.contains(n)) {
            if !order.contains(n) {
                order.push(n.clone());
            }
            return; // the whole subtree is one variable
        }
        for k in n.kids() {
            preorder(k, repeated, order);
        }
    }
    preorder(old, &repeated, &mut order);
    if order.is_empty() || order.len() > 3 {
        return None; // keep rules compact (≤3 variables)
    }

    fn rewrite(n: &Node, order: &[Node], side: bool) -> Option<Node> {
        let _ = side;
        if matches!(n, Node::Const { .. }) {
            return Some(n.clone());
        }
        if order.contains(n) {
            let idx = order.iter().position(|x| x == n).unwrap();
            return Some(Node::Arg { idx: idx as u32 });
        }
        let kids: Vec<Option<Node>> = n.kids().iter().map(|k| rewrite(k, order, side)).collect();
        if kids.iter().any(|k| k.is_none()) {
            return None;
        }
        let k0 = kids.first()?.clone()?;
        let k1 = kids.get(1).cloned().flatten();
        Some(match n {
            Node::Arg { .. } => n.clone(),
            Node::Const { .. } => n.clone(),
            Node::Icmp { pred, .. } => Node::Icmp {
                pred: pred.clone(),
                kids: Rc::new((k0, k1?)),
            },
            Node::Sel { .. } => Node::Sel {
                kids: Rc::new((k0, kids.get(1).cloned().flatten()?, kids.get(2).cloned().flatten()?)),
            },
            Node::Add { .. } => Node::Add { kids: Rc::new((k0, k1?)) },
            Node::Sub { .. } => Node::Sub { kids: Rc::new((k0, k1?)) },
            Node::Mul { .. } => Node::Mul { kids: Rc::new((k0, k1?)) },
            Node::Shl { .. } => Node::Shl { kids: Rc::new((k0, k1?)) },
            Node::LShr { .. } => Node::LShr { kids: Rc::new((k0, k1?)) },
            Node::AShr { .. } => Node::AShr { kids: Rc::new((k0, k1?)) },
            Node::And { .. } => Node::And { kids: Rc::new((k0, k1?)) },
            Node::Or { .. } => Node::Or { kids: Rc::new((k0, k1?)) },
            Node::Xor { .. } => Node::Xor { kids: Rc::new((k0, k1?)) },
            Node::UDiv { .. } => Node::UDiv { kids: Rc::new((k0, k1?)) },
            Node::SDiv { .. } => Node::SDiv { kids: Rc::new((k0, k1?)) },
            Node::URem { .. } => Node::URem { kids: Rc::new((k0, k1?)) },
            Node::SRem { .. } => Node::SRem { kids: Rc::new((k0, k1?)) },
            Node::Cttz { .. } => Node::Cttz { kids: Rc::new(k0) },
            Node::Ctlz { .. } => Node::Ctlz { kids: Rc::new(k0) },
            Node::Ctpop { .. } => Node::Ctpop { kids: Rc::new(k0) },
            Node::ClMul { .. } => Node::ClMul { kids: Rc::new((k0, k1?)) },
            Node::Ovf { .. } => Node::Ovf { kids: Rc::new((k0, k1?)) },
        })
    }

    let lhs = rewrite(old, &order, true)?;
    let rhs = rewrite(new, &order, false)?;
    if lhs == rhs {
        return None;
    }
    Some((lhs, rhs))
}

/// The full induction: (original, discovered) → a validated LearnedRule.
pub fn induce_rule(
    original: &Node,
    discovered: &Node,
    w: u32,
    origin: &str,
) -> Option<LearnedRule> {
    let (old, new) = outermost_divergence(original, discovered);
    // compactness: the divergent region must be small on both sides
    if size(old) > 8 || size(new) > 8 {
        return None;
    }
    let (lhs, rhs) = abstract_pair(old, new)?;
    // the rule must be general: at least one variable, and both sides must
    // mention the SAME variable set (else the rule is not a renaming-safe
    // pattern)
    let vars_of = |n: &Node| -> Vec<u32> {
        let mut v = Vec::new();
        fn walk(n: &Node, v: &mut Vec<u32>) {
            if let Node::Arg { idx } = n {
                if !v.contains(idx) {
                    v.push(*idx);
                }
            }
            for k in n.kids() {
                walk(k, v);
            }
        }
        walk(n, &mut v);
        v.sort_unstable();
        v
    };
    // the rule must be general: at least one variable on the lhs, and every
    // variable the rhs mentions must be bound by the lhs (renaming-safe);
    // lhs-only variables are fine (they cancel — e.g. (x+y)-(y-z) → x+z)
    if vars_of(&lhs).is_empty() || !vars_of(&rhs).iter().all(|v| vars_of(&lhs).contains(v)) {
        return None;
    }
    // the poisoning defense: oracle validation over 256 tuples
    if !validate_rule(&lhs, &rhs, w) {
        return None;
    }
    let id = format!("{:016x}", hash_tree(&lhs, w) ^ hash_tree(&rhs, w).rotate_left(29) ^ (w as u64));
    Some(LearnedRule {
        id,
        width: w,
        lhs,
        rhs,
        origin: origin.to_string(),
        hits: 0,
    })
}

/// merge discovered rules into a library: dedupe by id, keep the hit
/// counts, cap the size (drop the least-used, then the newest — stable
/// and deterministic).
pub fn merge_library(seed: &[LearnedRule], discovered: &[LearnedRule], cap: usize) -> Vec<LearnedRule> {
    // v2.18 — CONTENT dedup joins the id dedup: the matrix compounds across
    // runs, and the synergy fuzzer re-derives the SAME compound body from
    // different seeds under different ids (three ids over one
    // comm-xor+id-xor-0 body in the wild). egglog REJECTS a program that
    // states one rule twice ("Rule already exists") — a duplicate-content
    // library failed 8/10 real soul-branch jobs before this fix. Same
    // (width, lhs, rhs) ⇒ keep the first id, merge the hit counts.
    let mut all: Vec<LearnedRule> = Vec::new();
    for r in seed.iter().chain(discovered.iter()) {
        if let Some(prev) = all.iter_mut().find(|x| x.id == r.id) {
            prev.hits = prev.hits.max(r.hits);
            continue;
        }
        if let Some(prev) = all
            .iter_mut()
            .find(|x| x.width == r.width && x.lhs == r.lhs && x.rhs == r.rhs)
        {
            prev.hits = prev.hits.max(r.hits);
            continue;
        }
        all.push(r.clone());
    }
    if all.len() > cap {
        all.sort_by(|a, b| b.hits.cmp(&a.hits).then_with(|| a.id.cmp(&b.id)));
        all.truncate(cap);
        all.sort_by(|a, b| a.id.cmp(&b.id));
    }
    all
}

/// count a hit on every rule whose id appears in the list
pub fn credit_hits(lib: &mut Vec<LearnedRule>, fired: &[String]) {
    for r in lib.iter_mut() {
        if fired.contains(&r.id) {
            r.hits += 1;
        }
    }
}

/// full-set equivalence re-check (used by the engine before emitting a
/// learned-rule-derived rewrite as a witnessed acceptance)
pub fn rule_proved_on(r: &LearnedRule, w: u32) -> bool {
    r.width == w && equiv(&r.lhs, &r.rhs, w, 64) == Verdict::Proved(64)
}
