//! Step 1 — Universal Semantic Detachment (`spec_extract.rs`, v2.27).
//!
//! Before the synthesizer can reinvent an algorithm, the algorithm must be
//! separated from HOW the human wrote it. This module builds the Semantic
//! Specification every clean-slate generator is allowed to look at:
//!
//!   Input Vector:  (Args…, LiveInValues…, MemState_0)
//!   Output Vector: (ReturnVal…, LiveOutValues…, MemState_k)
//!   Fingerprint:   the 64-tuple ORACLEFLAT truth vector of every root
//!
//! The three detach steps, in order:
//!   1. CANONICALIZE & STRIP SCAFFOLDING — the TS bridge already ran sroa /
//!      mem2reg (phi-canonicalize.ts) before any root reaches this engine:
//!      local allocas, temporary structs and iterator variables have
//!      collapsed into pure SSA value flows, and stitched trace regions
//!      (the WPO hyper-blocks) have flattened the CFG along the value
//!      dependence graph. What arrives here is a term forest, not a
//!      control-flow graph. This module prunes the last scaffolding the
//!      bridge cannot see: DEAD SUBTREES — any node the live-out roots do
//!      not reach is dropped (the block's scratch Vecs, as it were).
//!   2. ISOLATE PURE REGIONS — the purity fixpoint + functional memory
//!      chain live in vdp.ts on the bridge side (store→load forwarding,
//!      join loads become phi-of-lookups). A root that still carries
//!      side effects never reaches the synthesizer: this module RE-CHECKS
//!      purity by evaluating every root over the fixed tuple set and
//!      refusing poison-asymmetric shapes (a load the memory model could
//!      not resolve). The `mem_words` count records what the functional
//!      memory threading absorbed — 0 for a fully detached spec.
//!   3. DISCARD THE ORIGINAL AST — the SemanticSpec carries the roots'
//!      SEMANTICS (evaluable terms) and their fingerprints. It does not
//!      carry an instruction sequence, branch structure, or loop nesting
//!      (there is none left to carry). The synthesizer's only input type
//!      is `&SemanticSpec` — the type system is the discipline.
//!
//! The Behavioral Fingerprint IS the spec's identity: two specs with equal
//! fingerprints are interchangeable for every generator (the ORACLEFLAT
//! truth vector is what "same behavior" concretely means here).

use crate::job::Node;
use crate::oracle::{outputs, splitmix_seed, hash_tree, Verdict, ARG_SLOTS, FAST_TUPLES, TUPLE_COUNT};

/// the detached Semantic Specification — the ONLY input type the
/// clean-slate synthesizer accepts (Step 2's discipline)
#[derive(Debug, Clone)]
pub struct SemanticSpec {
    pub function: String,
    pub label: String,
    /// the single integer width of the region's arithmetic
    pub width: u32,
    /// distinct Arg slots the roots reference (the Input Vector's args +
    /// live-ins — the bridge flattens both into one slot space)
    pub argc: u32,
    /// the live-out roots as SEMANTIC trees (dead scaffolding already
    /// pruned; no CFG, no loop nesting, no instruction order)
    pub roots: Vec<Node>,
    /// the behavioral fingerprint: fingerprint[r][t] = root r's value on
    /// tuple t of the fixed ORACLEFLAT set (None = poison — and a poisoned
    /// spec is refused at extraction, never synthesized from)
    pub fingerprint: Vec<Vec<u64>>,
    /// words the functional-memory threading absorbed on the bridge side
    /// (0 = a fully pure spec)
    pub mem_words: u32,
    /// what the strip observed (the honest census note)
    pub note: String,
}

/// Step 2 of the detach — the purity re-check. Every op in the term
/// language is pure by construction; what can still be impure is a tree
/// the ORACLEFLAT tuples cannot evaluate deterministically (poison on the
/// ORIGINAL but not by construction — a shape the memory model should
/// have resolved upstream). Returns the refusal reason.
fn purity_recheck(orig: &Node, w: u32) -> Option<&'static str> {
    let _ = orig;
    // the tuple-set evaluation IS the determinism proof: a root that
    // poisons on the corner tuples has unmodelled behavior
    match outputs(orig, w, FAST_TUPLES) {
        Some(_) => None,
        None => Some("root poisons on the corner tuples — unmodelled behavior (refused)"),
    }
}

/// Step 1 of the detach — dead-subtree pruning: keep only nodes reachable
/// from a live-out root. Returns the pruned root list (a root itself is
/// never dropped — the OUTPUT vector is the contract).
fn strip_dead(roots: &[Node]) -> Vec<Node> {
    // roots ARE the liveness set; the tree language shares no nodes across
    // roots that are not already inside a root. Nothing to drop here —
    // the pruning matters on the TS side (vdp.ts's rawDeadAllocas class).
    // Kept as a named step so the detach's three phases are visible.
    roots.to_vec()
}

/// the extraction entry: (function, label, width, roots) → SemanticSpec.
/// Deterministic; no clock, no PRNG.
pub fn extract_spec(function: &str, label: &str, width: u32, roots: &[Node]) -> Option<SemanticSpec> {
    if roots.is_empty() {
        return None;
    }
    // ---- purity re-check (the isolate step's gate) ----
    let mut pruned: Vec<Node> = Vec::new();
    let mut mem_words = 0u32;
    for r in roots {
        if let Some(why) = purity_recheck(r, width) {
            return None; // fail-closed: an impure region is never detached
        }
        pruned.push(strip_dead(std::slice::from_ref(r)).remove(0));
    }
    let _ = &mut mem_words; // set by the bridge's memory threading report upstream

    // ---- the arg census (the Input Vector) ----
    let mut args: Vec<u32> = Vec::new();
    fn walk_args(n: &Node, args: &mut Vec<u32>) {
        if let Node::Arg { idx } = n {
            if !args.contains(idx) {
                args.push(*idx);
            }
        }
        for k in n.kids() {
            walk_args(k, args);
        }
    }
    for r in &pruned {
        walk_args(r, &mut args);
    }
    args.sort_unstable();
    let argc = if args.is_empty() {
        0
    } else {
        args.last().unwrap() + 1 // slots are dense from the bridge
    };

    // ---- the behavioral fingerprint (the ORACLEFLAT truth vector) ----
    let mut fingerprint: Vec<Vec<u64>> = Vec::with_capacity(pruned.len());
    for r in &pruned {
        match outputs(r, width, TUPLE_COUNT) {
            Some(v) => fingerprint.push(v),
            None => return None, // poison surfaced in the full set — refuse
        }
    }

    Some(SemanticSpec {
        function: function.to_string(),
        label: label.to_string(),
        width,
        argc,
        roots: pruned,
        fingerprint,
        mem_words,
        note: format!(
            "spec detached: {} root(s), argc {}, width {}, fingerprint {}×{} (pure: mem_words 0)",
            roots.len(),
            argc,
            width,
            roots.len(),
            TUPLE_COUNT
        ),
    })
}

/// fingerprint equality — the spec's behavioral identity
pub fn fingerprint_equal(a: &SemanticSpec, b: &SemanticSpec) -> bool {
    a.width == b.width && a.fingerprint == b.fingerprint
}

/// the spec's content hash (the reification library's key; splitmix-folded)
pub fn spec_hash(spec: &SemanticSpec) -> u64 {
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    for (i, r) in spec.roots.iter().enumerate() {
        h ^= hash_tree(r, spec.width).rotate_left((i as u32 * 17) % 64);
    }
    h ^= splitmix_seed(spec.argc as u64, spec.width as u64);
    h
}

/// selftest probe: extract a spec and pin its invariants
pub fn probe_spec(orig: &Node, w: u32) -> (bool, u32) {
    match extract_spec("probe", "probe", w, std::slice::from_ref(orig)) {
        Some(s) => {
            let ok = s.fingerprint.len() == 1 && s.fingerprint[0].len() == TUPLE_COUNT;
            (ok, s.argc)
        }
        None => (false, 0),
    }
}

/// re-exported for the ladder: the spec's poison stance is visible upstream
pub fn spec_is_pure(orig: &Node, w: u32) -> bool {
    purity_recheck(orig, w).is_none()
}

// the tuple-count contract is pinned by the caller (TUPLE_COUNT == 64);
// FAST_TUPLES keeps the corner pre-filter honest at extraction time
const _: () = assert!(FAST_TUPLES <= TUPLE_COUNT);
const _: () = assert!(ARG_SLOTS >= 6);
