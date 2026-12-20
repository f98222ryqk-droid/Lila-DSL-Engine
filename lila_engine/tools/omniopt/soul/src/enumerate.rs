//! Phase 4 — exhaustive enumeration for tiny blocks.
//!
//! Stochastic search is probabilistically complete; for tiny blocks (the
//! hot inner loops, the SEL diamonds, the bit manipulations) enumeration
//! can be EXHAUSTIVE within a bounded space:
//!
//!   for n = 1..=MAX_NODES:            (shortest first)
//!     for shape in shapes(n):          (canonical order)
//!       for ops in opsⁿ:               (fixed op order, latency-budget pruned)
//!         for leaves in poolⁿ⁺¹:       (pool in priority order)
//!           cost gate → oracle-check → cheapest equivalent at the
//!           smallest n is the shortest expressible form.
//!
//! Determinism: the candidate cap is a COUNT, never a clock; generation
//! order is fixed (op-major, then left, then right); the cost gate runs
//! BEFORE the oracle (a candidate that cannot beat the incumbent never
//! spends tuples); generation itself is latency-budget pruned (a subtree
//! whose partial latency already exceeds the acceptance budget is never
//! built). Same block in, same candidates out, bit-identical builds.

use crate::axioms::{const_node, const_whitelist, make_bin, ENUM_OPS};
use crate::job::Node;
use crate::latency::{cost10, pareto_improves, tree_nodes};
use crate::oracle::{outputs, Checker, Verdict, FAST_TUPLES, TUPLE_COUNT};

pub const MAX_NODES: u32 = 2;
/// deterministic candidate budget (cost-gated trees) — sized so the worst
/// case stays inside the per-block wall budget on this hardware class
pub const CANDIDATE_CAP: usize = 24_000;
/// n=3 is attempted only when the pool is tiny enough to stay exhaustive
const N3_MAX_POOL: usize = 4;

pub struct EnumOutcome {
    pub best: Option<Node>,
    pub candidates: u32,
    pub oracle_checks: u32,
}

/// all proper subterms of the tree (excluding the root), smallest-first
pub fn subterms(n: &Node) -> Vec<Node> {
    let mut out: Vec<Node> = Vec::new();
    fn walk(n: &Node, out: &mut Vec<Node>) {
        for k in n.kids() {
            if !out.contains(k) {
                out.push(k.clone());
            }
            walk(k, out);
        }
    }
    walk(n, &mut out);
    out.sort_by_key(|s| tree_nodes(s));
    out.truncate(8);
    out
}

pub fn args_of(n: &Node) -> Vec<Node> {
    let mut out: Vec<Node> = Vec::new();
    fn walk(n: &Node, out: &mut Vec<Node>) {
        if let Node::Arg { idx } = n {
            if !out.iter().any(|a| matches!(a, Node::Arg { idx: i } if i == idx)) {
                out.push(n.clone());
            }
        }
        for k in n.kids() {
            walk(k, out);
        }
    }
    walk(n, &mut out);
    out.sort_by_key(|a| match a {
        Node::Arg { idx } => *idx,
        _ => 0,
    });
    out
}

/// all subtrees with exactly `k` internal nodes over (ops × pool) whose
/// total latency ≤ `max_lat`, deterministic order (op-major, then left,
/// then right). Latency-budget pruning happens DURING generation: a
/// subtree that already exceeds the budget is never built.
pub fn collect_subtrees(k: u32, pool: &[Node], max_lat: u32, out: &mut Vec<Node>) {
    if k == 0 {
        out.extend(pool.iter().cloned());
        return;
    }
    for op in ENUM_OPS {
        let head = match op {
            "add" | "sub" | "shl" | "lshr" | "ashr" | "and" | "or" | "xor" => 1u32,
            _ => 3u32, // mul
        };
        if head > max_lat {
            continue; // this op cannot fit the budget at this node
        }
        for lk in 0..k {
            let rk = k - 1 - lk;
            let mut lefts: Vec<Node> = Vec::new();
            collect_subtrees(lk, pool, max_lat - head, &mut lefts);
            let mut rights: Vec<Node> = Vec::new();
            collect_subtrees(rk, pool, max_lat - head, &mut rights);
            for l in &lefts {
                for r in &rights {
                    if let Some(t) = make_bin(op, l.clone(), r.clone()) {
                        out.push(t);
                    }
                }
            }
        }
    }
}

/// streamed variant of `collect_subtrees` for the SEARCH tiers (v2.6,
/// STRATIFIED): only the child levels (sizes < k, per distinct child
/// budget) are materialized — each in BALANCED per-op order — and the top
/// level is yielded one tree at a time through `f`, ROUND-ROBIN across
/// (op × split) buckets with the smaller side's cursor advancing fastest.
///
/// WHY THE v2.5 STREAMING EXISTED: the k=3 cross-product over a pool of 8
/// is (9·P²)² ≈ 9M heap-allocated trees ≈ 2.3 GB — generated up-front by
/// `collect_subtrees` even though a 24k candidate budget only ever
/// EVALUATES the first 24k (ben-hash main:126 was the OOM-killed proof).
/// O(1) top-level memory, fixed.
///
/// WHY THE v2.6 STRATIFICATION: the omnibench re-measure showed the v2.5
/// order (op-major, byte-identical to `collect_subtrees`) burns a whole
/// 24k budget INSIDE the add/sub/mul region of the n=2 (0,1) split — on
/// ben-hash main:156, 24k proposals, every single one killed by the
/// 16-tuple E pre-check (384000 = 24000×16, zero full checks), and not
/// ONE and/or/xor candidate was ever generated — the exact groups where
/// the only CEGIS win to date (the selftest showcase, a bit-manipulation
/// form) lives. ENUM_OPS puts the bit groups last, so any op-major
/// prefix starves them. The redesign:
///
///   * child levels are BALANCED across the 9 ops (per-op sublists
///     interleaved round-robin), so any prefix of a level vec samples
///     every op group of that level;
///   * the top level is ROUND-ROBIN across (op × split) buckets — every
///     bucket receives 1/(9k) of the budget per cycle, so a fixed budget
///     covers every op group instead of the first 2-3;
///   * within a bucket the SMALLER side's cursor advances fastest (ties:
///     left), so the leaf pool — including tier-2's subterm-fusion
///     leaves — is fully covered at every sampled right value.
///
/// v2.7 — observational-equivalence accounting for one tier's memo
/// build: `built` = level trees the generator constructed, `kept` =
/// behavioral representatives that survived elimEquivalents. The ratio
/// is the literature's exponential-savings claim made visible: every
/// dropped duplicate is a subtree no bucket ever pairs again.
#[derive(Default)]
pub struct OeReport {
    pub built: u32,
    pub kept: u32,
}

/// the elimEquivalents step (Solar-Lezama's bottom-up search lecture;
/// Albarghouthi–Gulwani–Kinkaid and, independently, Udupa et al.):
/// after every grow step the plist is pruned to one representative per
/// OBSERVED behavior on the test set — "each equivalent program that is
/// eliminated spares constructing the exponentially many programs that
/// could be constructed from that sub-program". Here the test set is
/// the oracle's FIXED 64-tuple set and the plist is each memo level:
/// a level tree that agrees with another on ALL 64 tuples is
/// interchangeable in every parent the buckets can build (a parent's
/// outputs are a pure function of its children's outputs), so the
/// duplicate is dropped BEFORE any bucket ever pairs it. Exact for
/// this oracle: acceptance is equivalence on the same fixed set.
/// Poison (a shift ≥ width on some tuple) is its own single class —
/// poison trees die at the E-check regardless.
///
/// Representative policy: MINIMUM cost10; ties → the stratified
/// order's first occurrence KEEPS ITS POSITION (a later, cheaper
/// member of the class replaces the tree AT that position) — the
/// level order stays a pure function of its content. Deterministic
/// by construction: fixed tuple set, fixed level order, fixed cost.
fn dedup_level(lvl: Vec<Node>, w: u32, oe: &mut OeReport) -> Vec<Node> {
    oe.built += lvl.len() as u32;
    if lvl.len() < 2 {
        oe.kept += lvl.len() as u32;
        return lvl;
    }
    let mut kept: Vec<Node> = Vec::with_capacity(lvl.len());
    // v2.21 — the class key is a 64-bit fold of the outputs, confirmed
    // by an exact arena compare on hit: the same "hash the content,
    // compare the content" discipline std's HashMap applied to its
    // Option<Vec<u64>> keys, minus the per-tree 512-byte Vec alloc and
    // the SipHash of it. The arena holds ONE u64 row per CLASS (a new
    // row is appended only when a new class is created); duplicates
    // cost a fold + a slice compare. Poison is its own single class.
    let mut arena: Vec<u64> = Vec::new();
    let mut ranges: Vec<(u32, u32)> = Vec::new(); // per class: (start, len)
    let mut class_of: std::collections::HashMap<u64, Vec<usize>> =
        std::collections::HashMap::with_capacity(lvl.len());
    let mut scratch: Vec<u64> = Vec::with_capacity(TUPLE_COUNT);
    const POISON_KEY: u64 = u64::MAX;
    for t in lvl {
        let mut ck = Checker::new(&t, w);
        let key = if ck.outs_into(TUPLE_COUNT, &mut scratch) {
            // fold: FNV over the 64 outputs (any exact-confirmable fold;
            // collisions only cost a compare)
            let mut h: u64 = 0xcbf29ce484222325;
            for v in scratch.iter() {
                h = (h ^ *v).wrapping_mul(0x100000001b3);
            }
            h
        } else {
            POISON_KEY
        };
        let mut hit: Option<usize> = None;
        if let Some(bucket) = class_of.get(&key) {
            for &rep in bucket {
                let (s, l) = ranges[rep];
                let same = if key == POISON_KEY {
                    true // both poison — the single poison class
                } else {
                    scratch.len() == l as usize
                        && scratch.as_slice() == &arena[s as usize..s as usize + l as usize]
                };
                if same {
                    hit = Some(rep);
                    break;
                }
            }
        }
        match hit {
            Some(rep) => {
                if cost10(&t) < cost10(&kept[rep]) {
                    kept[rep] = t; // cheaper member of the class, same slot
                }
            }
            None => {
                let idx = kept.len();
                if key != POISON_KEY {
                    let start = arena.len() as u32;
                    arena.extend_from_slice(&scratch);
                    ranges.push((start, scratch.len() as u32));
                } else {
                    ranges.push((0, 0)); // poison class — no arena row
                }
                class_of.entry(key).or_default().push(idx);
                kept.push(t);
            }
        }
    }
    oe.kept += kept.len() as u32;
    kept
}

/// Still a pure function of (k, pool, max_lat, w): no PRNG, no clock —
/// same inputs, same candidate sequence. `collect_subtrees` (the
/// enumerate tier) is UNCHANGED: its tiny-block gates keep it exhaustive
/// and its "first generated" tie-break is order-sensitive.
pub fn for_each_subtree(
    k: u32,
    pool: &[Node],
    max_lat: u32,
    w: u32,
    oe: &mut OeReport,
    f: &mut dyn FnMut(Node) -> bool,
) {
    let dbg_fesc = std::env::var("SOUL_DEBUG").is_ok();
    if k == 0 {
        for p in pool {
            if !f(p.clone()) {
                return;
            }
        }
        return;
    }
    let op_head = |op: &str| -> u32 {
        match op {
            "add" | "sub" | "shl" | "lshr" | "ashr" | "and" | "or" | "xor" => 1u32,
            _ => 3u32, // mul
        }
    };
    // one level of the grammar: per-op sublists (split lk ascending,
    // l-outer/r-inner as before), then interleaved round-robin across the
    // 9 ops so any PREFIX of the level samples every op group
    fn build_level(
        n: u32,
        budget: u32,
        pool: &[Node],
        memo: &std::collections::HashMap<(u32, u32), Vec<Node>>,
    ) -> Vec<Node> {
        if n == 0 {
            return pool.to_vec();
        }
        let mut per_op: Vec<Vec<Node>> = Vec::with_capacity(ENUM_OPS.len());
        for op in ENUM_OPS {
            let head = match op {
                "add" | "sub" | "shl" | "lshr" | "ashr" | "and" | "or" | "xor" => 1u32,
                _ => 3u32,
            };
            let mut sublist: Vec<Node> = Vec::new();
            if head <= budget {
                for lk in 0..n {
                    let rk = n - 1 - lk;
                    // v2.21 — READ the memo levels as slices: the old code
                    // deep-cloned the whole Vec<Node> per op × per split
                    // (at k=3 that was ~54 full level copies of Box/String
                    // trees per level build). The pairing clone below is
                    // the only copy a built tree pays.
                    let lefts: &[Node] = memo.get(&(lk, budget - head)).map(|v| v.as_slice()).unwrap_or(&[]);
                    let rights: &[Node] = memo.get(&(rk, budget - head)).map(|v| v.as_slice()).unwrap_or(&[]);
                    for l in lefts {
                        for r in rights {
                            if let Some(t) = make_bin(op, l.clone(), r.clone()) {
                                sublist.push(t);
                            }
                        }
                    }
                }
            }
            per_op.push(sublist);
        }
        let total: usize = per_op.iter().map(|v| v.len()).sum();
        let max_len = per_op.iter().map(|v| v.len()).max().unwrap_or(0);
        let mut out: Vec<Node> = Vec::with_capacity(total);
        for i in 0..max_len {
            for v in per_op.iter_mut() {
                if i < v.len() {
                    // v2.21 — MOVE the tree out (each slot is read exactly
                    // once as i sweeps; the old code cloned every tree a
                    // second time here). Order is identical.
                    out.push(std::mem::replace(&mut v[i], crate::axioms::const_node(0)));
                }
            }
        }
        out
    }
    // every (size < k, budget) level the top level can read — reachable
    // budgets by subtracting head costs along the depth (≤ 3^k distinct,
    // k ≤ 3 → tiny); ascending budget (a level reads only strictly
    // smaller budgets, so smaller-first means every read hits the memo)
    let mut budgets: Vec<u32> = Vec::new();
    let mut frontier = vec![max_lat];
    for _depth in 0..k {
        let mut next: Vec<u32> = Vec::new();
        for b in &frontier {
            for hb in [1u32, 3u32] {
                if *b >= hb {
                    let nb = b - hb;
                    if !next.contains(&nb) && !budgets.contains(&nb) {
                        next.push(nb);
                    }
                }
            }
        }
        budgets.extend(next.iter().copied());
        frontier = next;
        if frontier.is_empty() {
            break;
        }
    }
    budgets.sort_unstable();
    budgets.dedup();
    let sizes: Vec<u32> = (0..k).collect();
    let t_memo = if dbg_fesc { Some(crate::wasmtime::Instant::now()) } else { None };
    let mut memo: std::collections::HashMap<(u32, u32), Vec<Node>> = std::collections::HashMap::new();
    for &b in budgets.iter() {
        for &n in sizes.iter() {
            let raw = build_level(n, b, pool, &memo);
            // v2.7 — elimEquivalents at the plist granularity: the level
            // keeps one behavioral representative per 64-tuple output
            // class (min cost10, first position) BEFORE any bucket pairs
            // it — the literature's exponential savings, applied where
            // the duplicates are actually constructed
            let lvl = dedup_level(raw, w, oe);
            memo.insert((n, b), lvl);
        }
    }
    if let Some(t) = t_memo {
        eprintln!("[fesc-memo] k={} {:?}", k, t.elapsed());
    }
    // the top level: (op × split) buckets, one tree per bucket per cycle;
    // within a bucket the smaller side's cursor advances fastest (ties:
    // left) — smaller-fastest maximizes distinct PAIRS seen per sample
    // and fully covers the leaf side (the fusion leaves live there)
    struct Bucket<'a> {
        op: &'static str,
        lefts: &'a [Node],
        rights: &'a [Node],
        /// true ⇒ the LEFT cursor is the fast one
        lfast: bool,
        fast: usize,
        slow: usize,
        done: bool,
        /// the driver counts each exhausted bucket EXACTLY ONCE (a done
        /// bucket keeps answering None on every later call — without this
        /// flag `active` never reaches 0 and the wrap-up spins forever;
        /// this exact bug hung tier 1 whenever the tier's cap exceeded its
        /// space: 4800 > 2601 on the selftest junk blocks)
        counted: bool,
    }
    impl<'a> Bucket<'a> {
        fn next(&mut self) -> Option<Node> {
            loop {
                if self.done {
                    return None;
                }
                let (l, r) = if self.lfast { (self.fast, self.slow) } else { (self.slow, self.fast) };
                let t = make_bin(self.op, self.lefts[l].clone(), self.rights[r].clone());
                // advance the fast cursor; wrap advances the slow one
                self.fast += 1;
                let fast_len = if self.lfast { self.lefts.len() } else { self.rights.len() };
                let slow_len = if self.lfast { self.rights.len() } else { self.lefts.len() };
                if self.fast >= fast_len {
                    self.fast = 0;
                    self.slow += 1;
                }
                if self.slow >= slow_len {
                    self.done = true; // this was the last valid pair
                }
                if let Some(t) = t {
                    return Some(t);
                }
                // invalid shape (e.g. a non-const shift amount) — skipped,
                // never yielded, never counted
            }
        }
    }
    let mut buckets: Vec<Bucket> = Vec::new();
    for op in ENUM_OPS {
        let head = op_head(op);
        if head > max_lat {
            continue; // this op cannot fit the budget at the top level
        }
        for lk in 0..k {
            let rk = k - 1 - lk;
            // (lk, max_lat - head) for lk < k was built in the memo pass —
            // the fallback &[] only satisfies the type; it never survives
            // (empty sides are skipped two lines below)
            let lefts = memo.get(&(lk, max_lat - head)).map(|v| v.as_slice()).unwrap_or(&[]);
            let rights = memo.get(&(rk, max_lat - head)).map(|v| v.as_slice()).unwrap_or(&[]);
            if lefts.is_empty() || rights.is_empty() {
                continue; // nothing to pair on this split
            }
            buckets.push(Bucket {
                op,
                lefts,
                rights,
                lfast: lefts.len() <= rights.len(),
                fast: 0,
                slow: 0,
                done: false,
                counted: false,
            });
        }
    }
    let mut active = buckets.len();
    if dbg_fesc {
        eprintln!("[fesc] k={} buckets={} memo_levels={} oe={}/{}", k, buckets.len(), memo.len(), oe.kept, oe.built);
    }
    let t_loop = if dbg_fesc { Some(crate::wasmtime::Instant::now()) } else { None };
    let mut yielded: u64 = 0;
    'cycles: while active > 0 {
        for b in buckets.iter_mut() {
            match b.next() {
                Some(t) => {
                    yielded += 1;
                    if !f(t) {
                        if let Some(t) = t_loop {
                            eprintln!("[fesc-loop] k={} yielded={} {:?} (early-stop)", k, yielded, t.elapsed());
                        }
                        return;
                    }
                }
                None => {
                    // next() answers None forever once done — count once
                    if !b.counted {
                        b.counted = true;
                        active -= 1;
                        if active == 0 {
                            break 'cycles;
                        }
                    }
                }
            }
        }
    }
    if let Some(t) = t_loop {
        eprintln!("[fesc-loop] k={} yielded={} {:?}", k, yielded, t.elapsed());
    }
}

/// Exhaustive search for a shorter/cheaper equivalent of `orig`.
/// Within each node-count tier the CHEAPEST equivalent wins (ties: first
/// generated); tiers run shortest-first and stop at the first tier with a
/// win (shortest-first acceptance).
pub fn enumerate_optimal(orig: &Node, w: u32, roots: &[crate::job::RootInput]) -> EnumOutcome {
    let mut outcome = EnumOutcome { best: None, candidates: 0, oracle_checks: 0 };
    let mut seen: std::collections::HashSet<Node> = std::collections::HashSet::new();

    // the original's oracle outputs, cached once (valid IR never poisons;
    // a poison here aborts the tier honestly)
    let (fast_outs, full_outs) = match (outputs(orig, w, FAST_TUPLES), outputs(orig, w, TUPLE_COUNT)) {
        (Some(f), Some(u)) => (f, u),
        _ => return outcome,
    };

    let args = args_of(orig);
    let mut const_pool: Vec<Node> = const_whitelist(roots, w).into_iter().map(const_node).collect();

    // n=1 pool: args + whitelist consts + original subterms (fusions)
    let mut pool_n1: Vec<Node> = args.clone();
    for c in const_pool.iter() {
        if !pool_n1.contains(c) {
            pool_n1.push(c.clone());
        }
    }
    for s in subterms(orig) {
        if !pool_n1.contains(&s) {
            pool_n1.push(s);
        }
    }
    // n=2 pool: args + top-4 consts — the 2-node space is op-major 162·P³,
    // so it stays exhaustive only for small arg counts
    let mut pool_n2: Vec<Node> = args.clone();
    const_pool.truncate(4);
    for c in const_pool.iter() {
        if !pool_n2.contains(c) {
            pool_n2.push(c.clone());
        }
    }
    // n=3 pool (tiny only): args + top-2 consts
    let mut pool_n3: Vec<Node> = args.clone();
    const_pool.truncate(2);
    for c in const_pool.iter() {
        if !pool_n3.contains(c) {
            pool_n3.push(c.clone());
        }
    }

    let orig_c10 = cost10(orig);
    let orig_lat = crate::latency::tree_latency(orig);
    let mut best_cost = orig_c10;
    let mut budget = CANDIDATE_CAP;

    let tiers: [(u32, bool, &[Node]); 3] = [
        (1, true, &pool_n1),
        (2, args.len() <= 2, &pool_n2),
        (3, args.len() <= 2 && pool_n3.len() <= N3_MAX_POOL, &pool_n3),
    ];
    for (n, run, pool) in tiers.iter() {
        if !*run {
            continue; // not exhaustively enumerable — skip honestly
        }
        // acceptance budget: cost10(t) < best_cost AND lat(t) ≤ orig_lat
        let max_lat = orig_lat.min(best_cost.saturating_sub(*n + 1) / 10);
        let mut trees: Vec<Node> = Vec::new();
        collect_subtrees(*n, pool, max_lat, &mut trees);

        let mut tier_best: Option<(Node, u32)> = None;
        let mut out_of_budget = false;
        // v2.7 — anytime tightening (branch-and-bound): the gate starts
        // at the incumbent and drops to every accepted win's cost, so a
        // candidate that cannot beat the running tier-best dies at the
        // cost gate without spending a single tuple. Never changes the
        // outcome: tier_best replaces only on STRICT improvement.
        let mut tier_gate = best_cost;
        for t in trees {
            if budget == 0 {
                out_of_budget = true;
                break;
            }
            if !seen.insert(t.clone()) {
                continue;
            }
            budget -= 1;
            outcome.candidates += 1;
            // cost gate BEFORE the oracle — a candidate that cannot win
            // never spends tuples. v2.21 — the Pareto gate reduces to its
            // LATENCY half: the cost half (cost10(t) < cost10(orig)) is
            // implied by c < tier_gate ≤ best_cost ≤ cost10(orig), and
            // orig's (lat, cost) walks are LOOP-INVARIANT — the old
            // pareto_improves re-walked the ORIGINAL four times per
            // candidate (walk_cost is O(n²) with structural compares:
            // the deep-block CEGIS walls were mostly this)
            // v2.22 — ONE walk for both gate halves (cost10 + latency)
            let (lat, c) = crate::latency::cost_both(&t);
            if c >= tier_gate || lat > orig_lat {
                continue;
            }
            // fast pre-filter (cached outputs, 16 tuples), then the full set
            // — v2.21: ONE compile per candidate; the full pass resumes
            // at tuple 16 (the prefix the filter already proved). The
            // counter counts TUPLES ACTUALLY SPENT: 16 + 48 = 64 per
            // survivor, down from the walk's 16 + 64 = 80 (the old full
            // pass re-evaluated the filter's prefix)
            outcome.oracle_checks += FAST_TUPLES as u32;
            let mut ck = Checker::new(&t, w);
            if ck.equiv_outs(&fast_outs) != Verdict::Proved(FAST_TUPLES) {
                continue;
            }
            outcome.oracle_checks += (TUPLE_COUNT - FAST_TUPLES) as u32;
            if ck.equiv_outs_from(&full_outs, FAST_TUPLES) != Verdict::Proved(TUPLE_COUNT) {
                continue;
            }
            if tier_best.as_ref().map(|(_, bc)| c < *bc).unwrap_or(true) {
                tier_best = Some((t, c));
                tier_gate = c;
            }
        }

        if let Some((t, c)) = tier_best {
            outcome.best = Some(t);
            best_cost = c;
        }
        // continue to deeper tiers only if they could still beat the
        // incumbent: n nodes cost ≥ 11n (latency ≥ 1 per node)
        if best_cost <= 11 * (n + 1) {
            break;
        }
        if out_of_budget || budget == 0 {
            break;
        }
    }
    outcome
}
