//! DISCOVERY (v2.38) — new math from scratch, verified by the engine's
//! own oracle. Not a canned rule list: a search that CONSTRUCTS pairs
//! of small expressions over a fresh vocabulary (arg slots the library
//! rules never mention), groups them by oracle behavior, and extracts
//! the pairs whose outputs agree on every tuple — candidate identities.
//!
//! The verification chain (the same one learned rules pass through):
//!   1. oracle equivalence over the canonical 64-tuple corner set × 4
//!      argument permutations (induce::validate_rule — 256 checks);
//!   2. semantic novelty: a candidate that the EXISTING axiom set
//!      already derives (rewrites_at finds lhs → rhs in one step) is
//!      not NEW math — reported as "already derivable" and excluded
//!      from the discovery output (it would be a no-op in saturation);
//!   3. cost asymmetry: the rewrite must cut cost10 (a rule that makes
//!      code slower is a regression, not a discovery) — both
//!      directions are considered, the cheaper side is the rhs.
//!
//! The output is a standard LearnedRule library — the same file the
//! OPTIMIZE tab takes as --rules, so a discovery feeds straight back
//! into optimization (the Phase-3 feedback loop, now user-drivable).

use crate::axioms::{self, make_bin, rewrites_at};
use crate::induce::{self};
use crate::job::{LearnedRule, Node};
use crate::latency::cost10;
use crate::oracle::{hash_tree, tuple_set, ARG_SLOTS};
use std::collections::HashMap;
use std::rc::Rc;

/// what one discovery search found
#[derive(Debug, Clone)]
pub struct DiscoveryReport {
    pub width: u32,
    /// expression shapes enumerated (lhs candidates)
    pub lhs_enumerated: u32,
    /// rhs candidates enumerated (the comparison pool)
    pub rhs_enumerated: u32,
    /// pairs with identical oracle outputs (pre-verification)
    pub candidate_pairs: u32,
    /// candidates that failed the full 256-tuple battery
    pub rejected_by_oracle: u32,
    /// candidates the existing axioms already derive (not new)
    pub already_derivable: u32,
    /// candidates where neither direction cuts cost
    pub no_cost_win: u32,
    /// the discoveries: verified, novel, cost-cutting rules
    pub rules: Vec<LearnedRule>,
    /// the wall clock the search itself took (ms)
    pub search_ms: u128,
}

/// the DSL a discovered rule prints as (the same text the OPTIMIZE
/// editor takes, so a discovery can be pasted straight into a job)
pub fn rule_to_dsl(r: &LearnedRule) -> String {
    format!(
        "; {} (w{}, id {})\n{} → {}\n",
        r.origin,
        r.width,
        r.id,
        node_to_dsl(&r.lhs),
        node_to_dsl(&r.rhs)
    )
}

/// render a Node as the DSL expression text
pub fn node_to_dsl(n: &Node) -> String {
    match n {
        Node::Arg { idx } => format!("a{idx}"),
        Node::Const { v } => format!("c:{v}"),
        Node::Add { kids } => fmt2("add", kids),
        Node::Sub { kids } => fmt2("sub", kids),
        Node::Mul { kids } => fmt2("mul", kids),
        Node::Shl { kids } => fmt2("shl", kids),
        Node::LShr { kids } => fmt2("lshr", kids),
        Node::AShr { kids } => fmt2("ashr", kids),
        Node::And { kids } => fmt2("and", kids),
        Node::Or { kids } => fmt2("or", kids),
        Node::Xor { kids } => fmt2("xor", kids),
        Node::UDiv { kids } => fmt2("udiv", kids),
        Node::SDiv { kids } => fmt2("sdiv", kids),
        Node::URem { kids } => fmt2("urem", kids),
        Node::SRem { kids } => fmt2("srem", kids),
        Node::ClMul { kids } => fmt2("clmul", kids),
        Node::Ovf { kids } => fmt2("ovf", kids),
        Node::Icmp { pred, kids } => {
            format!("icmp.{}({},{})", pred, node_to_dsl(&kids.0), node_to_dsl(&kids.1))
        }
        Node::Sel { kids } => format!(
            "sel({},{},{})",
            node_to_dsl(&kids.0),
            node_to_dsl(&kids.1),
            node_to_dsl(&kids.2)
        ),
        Node::Cttz { kids } => format!("cttz({})", node_to_dsl(kids)),
        Node::Ctlz { kids } => format!("ctlz({})", node_to_dsl(kids)),
        Node::Ctpop { kids } => format!("ctpop({})", node_to_dsl(kids)),
    }
}

fn fmt2(op: &str, kids: &Rc<(Node, Node)>) -> String {
    format!("{op}({},{})", node_to_dsl(&kids.0), node_to_dsl(&kids.1))
}

/// the fresh vocabulary for discovery: two argument slots (0/1 — the
/// first two tuple slots, which vary across the whole corner battery).
/// Discovery builds its identities over these bare variables, so what
/// it finds are general identities, not block-specific accidents.
const DISCOVERY_ARGS: [u32; 2] = [0, 1];

/// build the lhs candidate pool: all unary/binary trees over the two
/// discovery args and a small const set, to the depth budget. This is
/// exhaustive for depth 2 (the class where the good identities live:
/// (a+b)², xor self-cancel, mask tricks …), sampled for deeper.
fn lhs_pool(width: u32, depth: u32) -> Vec<Node> {
    let mut pool: Vec<Node> = Vec::new();
    // leaves: a8, a9, and the small interesting constants
    let mut leaves: Vec<Node> = DISCOVERY_ARGS.iter().map(|&i| arg_node(i)).collect();
    for c in small_consts(width) {
        leaves.push(Node::Const { v: c.to_string().into() });
    }
    pool.extend(leaves.iter().cloned());
    if depth < 2 {
        return dedupe_nodes(pool);
    }
    // depth-2: every op over every leaf pair (commutative ops: ordered
    // pairs deduped by the canonical-form filter at the end)
    let ops = [
        "add", "sub", "mul", "shl", "lshr", "ashr", "and", "or", "xor",
    ];
    let mut level2 = Vec::new();
    for op in ops {
        for a in &leaves {
            for b in &leaves {
                if let Some(n) = make_bin(op, a.clone(), b.clone()) {
                    level2.push(n);
                }
            }
        }
    }
    pool.extend(level2);
    if depth < 3 {
        return dedupe_nodes(pool);
    }
    // depth-3 (sampled): ops over (level2 × leaves) — the (a+b)*(a+b)
    // and mask-mask shapes. Full cross would be large; the sampler
    // takes every k-th pair to bound the search.
    let mut level3 = Vec::new();
    let l2: Vec<Node> = dedupe_nodes(pool.clone());
    let stride = (l2.len() / 600).max(1);
    for op in ops {
        for (i, a) in l2.iter().enumerate().step_by(stride) {
            for b in &leaves {
                if let Some(n) = make_bin(op, a.clone(), b.clone()) {
                    level3.push(n);
                }
            }
        }
    }
    pool.extend(level3);
    dedupe_nodes(pool)
}

fn arg_node(i: u32) -> Node {
    Node::Arg { idx: i }
}

/// the const set: 0, 1, 2, and width-specific specials (all-ones, the
/// high nibble) — the constants real arith/bit identities use
fn small_consts(w: u32) -> Vec<i64> {
    let mask: u64 = if w >= 64 { u64::MAX } else { (1u64 << w) - 1 };
    vec![0, 1, 2, mask as i64, (mask << (w.saturating_sub(4)) & mask) as i64]
}

/// structural dedupe (Node is Eq+Hash — a HashMap keyed by clone)
fn dedupe_nodes(v: Vec<Node>) -> Vec<Node> {
    let mut seen: std::collections::HashSet<u64> = Default::default();
    let mut out = Vec::with_capacity(v.len());
    for n in v {
        let h = hash_tree(&n, 64);
        if seen.insert(h) {
            out.push(n);
        }
    }
    out
}

/// a wasm-safe clock: Instant natively, JS Date.now via js_sys on
/// wasm32 (std::time is unsupported there — the panic this replaced
/// killed the discovery run mid-handler)
fn now_ms() -> u128 {
    #[cfg(target_arch = "wasm32")]
    {
        js_sys::Date::now() as u128
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0)
    }
}

/// one discovery pass: enumerate → group by behavior → verify → filter
/// → rules. `budget_ms` bounds the enumeration loop (the wasm CAP
/// plane) — a smaller budget simply explores fewer shapes, it never
/// returns wrong rules (verification is not budgeted).
pub fn discover(width: u32, depth: u32, budget_ms: u32) -> DiscoveryReport {
    let t0 = now_ms();
    let pool = lhs_pool(width, depth);
    let lhs_count = pool.len() as u32;
    let tuples = tuple_set();

    // ---- behavior grouping: compile every candidate once, evaluate on
    // the corner tuples, hash the output vector — same hash = same
    // behavior = identity candidate (the same trick the enumerator
    // uses, applied to a fresh vocabulary)
    #[derive(Clone)]
    struct Compiled {
        node: Node,
        outs: Vec<u64>,
    }
    let mut compiled: Vec<Compiled> = Vec::with_capacity(pool.len());
    let mut behaviors: HashMap<u64, Vec<usize>> = HashMap::new();
    for node in pool.iter() {
        if (now_ms() - t0) as u32 > budget_ms && !compiled.is_empty() {
            // budget hit: keep what we have (verification is still full)
            break;
        }
        let mut checker = crate::oracle::Checker::new(node, width);
        let mut outs = Vec::with_capacity(tuples.len());
        for env in tuples.iter() {
            match checker.eval_env(env) {
                Some(v) => outs.push(v),
                None => {
                    outs.clear();
                    break; // poison/div-by-zero shape: skip this candidate
                }
            }
        }
        if outs.is_empty() {
            continue;
        }
        let mut h = 0xcbf29ce484222325u64;
        for o in &outs {
            h = (h ^ o).wrapping_mul(0x100000001b3);
        }
        behaviors.entry(h).or_default().push(compiled.len());
        compiled.push(Compiled { node: node.clone(), outs });
    }
    let _ = &mut behaviors;

    // ---- pair extraction within behavior groups. Canonical form: the
    // group's CHEAPEST member is the representative; every pricier
    // member yields ONE rule (pricier → representative). This kills the
    // combinatorial junk (20 variants of "x → some-zero-expr" collapse
    // to x → c:0 against the cheapest zero).
    let mut candidate_pairs: u32 = 0;
    let mut rejected = 0u32;
    let mut derivable = 0u32;
    let mut no_win = 0u32;
    let mut rules: Vec<LearnedRule> = Vec::new();
    let mut seen_ids: std::collections::HashSet<String> = Default::default();
    for (_h, idxs) in behaviors.iter() {
        if idxs.len() < 2 {
            continue;
        }
        // the representative: cheapest node (ties → smaller hash for determinism)
        let rep = *idxs
            .iter()
            .min_by_key(|&&i| (cost10(&compiled[i].node), hash_tree(&compiled[i].node, width)))
            .unwrap();
        for &i in idxs.iter() {
            if i == rep {
                continue;
            }
            let (lhs, rhs) = (&compiled[i].node, &compiled[rep].node);
            candidate_pairs += 1;
            if hash_tree(lhs, width) == hash_tree(rhs, width) {
                continue; // structurally identical after normalization
            }
            // a discovery must cut cost
            if cost10(lhs) <= cost10(rhs) {
                no_win += 1;
                continue;
            }
            // full verification battery (256 tuples × 4 perms)
            if !induce::validate_rule(lhs, rhs, width) {
                rejected += 1;
                continue;
            }
            // novelty: the axiom set (plus the empty learned set) must
            // NOT already derive lhs → rhs in one step
            let known = rewrites_at(lhs, width, &[]);
            if known.iter().any(|(_, n)| n == rhs) {
                derivable += 1;
                continue;
            }
            let id = format!("{:016x}", rule_hash(lhs, rhs, width));
            if !seen_ids.insert(id.clone()) {
                continue;
            }
            rules.push(LearnedRule {
                id,
                width,
                lhs: lhs.clone(),
                rhs: rhs.clone(),
                origin: "discovered:v2.38".to_string(),
                hits: 0,
            });
        }
    }
    rules.sort_by_key(|r| cost10(&r.lhs));
    let report = DiscoveryReport {
        width,
        lhs_enumerated: lhs_count,
        rhs_enumerated: pool.len() as u32,
        candidate_pairs,
        rejected_by_oracle: rejected,
        already_derivable: derivable,
        no_cost_win: no_win,
        rules,
        search_ms: now_ms() - t0,
    };
    report
}

fn rule_hash(lhs: &Node, rhs: &Node, w: u32) -> u64 {
    hash_tree(lhs, w) ^ hash_tree(rhs, w).rotate_left(29) ^ (w as u64)
}

/// the library JSON for a discovery (the --rules wire shape)
pub fn rules_to_json(rules: &[LearnedRule]) -> String {
    let mut s = String::from("[\n");
    for (i, r) in rules.iter().enumerate() {
        s.push_str("  {\n    \"id\": \"");
        s.push_str(&r.id);
        s.push_str("\",\n    \"width\": ");
        s.push_str(&r.width.to_string());
        s.push_str(",\n    \"lhs\": ");
        s.push_str(&node_json(&r.lhs));
        s.push_str(",\n    \"rhs\": ");
        s.push_str(&node_json(&r.rhs));
        s.push_str(",\n    \"origin\": \"");
        s.push_str(&r.origin);
        s.push_str("\",\n    \"hits\": ");
        s.push_str(&r.hits.to_string());
        s.push_str("\n  }");
        if i + 1 < rules.len() {
            s.push(',');
        }
        s.push('\n');
    }
    s.push_str("]\n");
    s
}

/// hand-emit a Node as the tree JSON the job decoder takes (op/kids)
fn node_json(n: &Node) -> String {
    match n {
        Node::Arg { idx } => format!("{{\"op\":\"arg\",\"idx\":{idx}}}"),
        Node::Const { v } => format!("{{\"op\":\"const\",\"v\":\"{v}\"}}"),
        Node::Icmp { pred, kids } => format!(
            "{{\"op\":\"icmp\",\"pred\":\"{pred}\",\"kids\":[{},{}]}}",
            node_json(&kids.0),
            node_json(&kids.1)
        ),
        Node::Sel { kids } => format!(
            "{{\"op\":\"sel\",\"kids\":[{},{},{}]}}",
            node_json(&kids.0),
            node_json(&kids.1),
            node_json(&kids.2)
        ),
        Node::Cttz { kids } => format!("{{\"op\":\"cttz\",\"kids\":[{}]}}", node_json(kids)),
        Node::Ctlz { kids } => format!("{{\"op\":\"ctlz\",\"kids\":[{}]}}", node_json(kids)),
        Node::Ctpop { kids } => format!("{{\"op\":\"ctpop\",\"kids\":[{}]}}", node_json(kids)),
        bin => {
            let (op, k) = bin_op_of(bin);
            format!("{{\"op\":\"{op}\",\"kids\":[{},{}]}}", node_json(&k.0), node_json(&k.1))
        }
    }
}

fn bin_op_of(n: &Node) -> (&'static str, &Rc<(Node, Node)>) {
    match n {
        Node::Add { kids } => ("add", kids),
        Node::Sub { kids } => ("sub", kids),
        Node::Mul { kids } => ("mul", kids),
        Node::Shl { kids } => ("shl", kids),
        Node::LShr { kids } => ("lshr", kids),
        Node::AShr { kids } => ("ashr", kids),
        Node::And { kids } => ("and", kids),
        Node::Or { kids } => ("or", kids),
        Node::Xor { kids } => ("xor", kids),
        Node::UDiv { kids } => ("udiv", kids),
        Node::SDiv { kids } => ("sdiv", kids),
        Node::URem { kids } => ("urem", kids),
        Node::SRem { kids } => ("srem", kids),
        Node::ClMul { kids } => ("clmul", kids),
        Node::Ovf { kids } => ("ovf", kids),
        _ => unreachable!("not a bin op node"),
    }
}

/* ------------------------------------------------------------------ */
/* native tests                                                        */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// a discovery pass at depth 2 must find REAL identities: the
    /// oracle-verified, novel, cost-cutting set must be non-empty at
    /// w32 — and every rule must be a genuine equivalence (re-verify
    /// each one through validate_rule).
    #[test]
    fn discovery_finds_verified_rules() {
        let rep = discover(32, 2, 20_000);
        println!(
            "w32 d2: lhs={} pairs={} rejected={} derivable={} no_win={} rules={}",
            rep.lhs_enumerated, rep.candidate_pairs, rep.rejected_by_oracle,
            rep.already_derivable, rep.no_cost_win, rep.rules.len()
        );
        assert!(!rep.rules.is_empty(), "depth-2 discovery must find identities");
        for r in &rep.rules {
            // every reported rule must re-verify
            assert!(
                induce::validate_rule(&r.lhs, &r.rhs, r.width),
                "rule {} failed re-verification",
                r.id
            );
            // and must actually cut cost
            assert!(cost10(&r.rhs) < cost10(&r.lhs), "rule {} does not cut cost", r.id);
        }
    }

    /// the classic identities must be among the findings at depth 3
    /// (x*2 → x<<1 is a two-node equivalence the search cannot miss)
    #[test]
    fn discovery_finds_double_via_shift() {
        let rep = discover(32, 2, 20_000);
        let dsls: Vec<String> = rep.rules.iter().map(|r| format!("{} → {}", node_to_dsl(&r.lhs), node_to_dsl(&r.rhs))).collect();
        let has_double = dsls.iter().any(|d| {
            (d.contains("mul(a0,c:2)") || d.contains("mul(c:2,a0)") || d.contains("mul(a1,c:2)") || d.contains("mul(c:2,a1)"))
                && (d.contains("shl(") || d.contains("add("))
        });
        println!("rules found: {:#?}", dsls);
        assert!(has_double, "x*2 → x<<1 family must appear; got {dsls:?}");
    }

    /// the emitted library JSON must parse back through rules_from_json
    /// (the discovery output is loadable by the optimizer)
    #[test]
    fn discovery_json_roundtrip() {
        let rep = discover(32, 2, 20_000);
        assert!(!rep.rules.is_empty());
        let text = rules_to_json(&rep.rules);
        let back = crate::job::rules_from_json(&text).expect("library must parse");
        assert_eq!(back.len(), rep.rules.len());
        for (a, b) in back.iter().zip(rep.rules.iter()) {
            assert_eq!(a.id, b.id);
            assert_eq!(a.width, b.width);
            assert!(a.lhs == b.lhs, "lhs tree must round-trip");
            assert!(a.rhs == b.rhs, "rhs tree must round-trip");
        }
    }

    /// verification honesty: a KNOWN-FALSE pair must be rejected by the
    /// battery (feed it through discover's inner check via validate_rule)
    #[test]
    fn oracle_rejects_false_identity() {
        // (a+b) - b ≠ a in wrapping w32 arithmetic? Actually it IS equal
        // (add/sub associativity holds mod 2^32). Use a genuinely false
        // one: xor(a, 1) == or(a, 1) is FALSE (xor clears the bit when set)
        let lhs = make_bin("xor", arg_node(8), Node::Const { v: "1".into() }).unwrap();
        let rhs = make_bin("or", arg_node(8), Node::Const { v: "1".into() }).unwrap();
        assert!(!induce::validate_rule(&lhs, &rhs, 32));
    }
}
