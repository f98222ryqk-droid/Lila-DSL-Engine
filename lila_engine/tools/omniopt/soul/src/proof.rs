//! Bounded axiom-derivation search.
//!
//! The saturation engine (egglog) or the search tiers discover the
//! equivalence; THIS module produces the human/checker-verifiable
//! derivation chain for the specific (before, after) pair of each
//! rewrite: a BFS over single axiom applications. Every axiom lives in
//! axioms.rs (the single source of truth shared with the egglog program
//! and the mutation operator) — and every axiom id has a matching
//! structural checker in the TS prover (static/soul-proof.ts), which
//! re-validates each step independently (never trusts the engine).
//!
//! A rewrite with no derivable chain is not lost: the engine emits it as
//! a WITNESS rewrite (the oracle tuple certificate), which the TS prover
//! re-evaluates and the live differential gate owns. Chain > witness in
//! trust, but both are checked.

use std::rc::Rc;
use crate::axioms::rewrites_at;
use crate::job::{LearnedRule, Node};
use std::collections::HashMap;

pub const MAX_DEPTH: u32 = 8;
pub const MAX_VISITED: usize = 4_000;

/// one applicable rewrite at a subtree: (axiom id, rewritten subtree)
type StepHere = (String, Node);

fn same(a: &Node, b: &Node) -> bool {
    a == b
}

/// every subtree position as a kid-index path (root = [])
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
                // v2.27 — the alien intrinsics' spine rebuild
                Node::ClMul { .. } => Node::ClMul { kids: Rc::new((a, b)) },
                Node::Ovf { .. } => Node::Ovf { kids: Rc::new((a, b)) },
                _ => n.clone(),
            }
        }
    }
}

pub struct ChainStep {
    pub axiom: String,
    pub from: Node,
    pub to: Node,
}

/// BFS from `before` to `after` through single axiom applications.
/// Returns the ordered chain (before → … → after), or None when no chain
/// exists within the bounds — the caller then falls back to witness mode.
pub fn derive_chain(before: &Node, after: &Node, w: u32, learned: &[LearnedRule]) -> Option<Vec<ChainStep>> {
    if same(before, after) {
        return Some(vec![]); // identity — caller treats as "no rewrite"
    }
    // parent map: node → (node it came from, axiom, rewritten-node)
    let mut parent: HashMap<Node, (Node, String, Node)> = HashMap::new();
    let mut queue: std::collections::VecDeque<Node> = std::collections::VecDeque::new();
    let mut depth: HashMap<Node, u32> = HashMap::new();
    queue.push_back(before.clone());
    depth.insert(before.clone(), 0);
    let mut visited = 1usize;

    while let Some(cur) = queue.pop_front() {
        let d = *depth.get(&cur)? + 1;
        if d > MAX_DEPTH {
            break;
        }
        let mut paths = Vec::new();
        positions(&cur, vec![], &mut paths);
        for path in paths {
            if let Some(sub) = get_at(&cur, &path) {
                let steps: Vec<StepHere> = rewrites_at(sub, w, learned);
                for (axiom, rewritten) in steps {
                    let next = replace_at(&cur, &path, &rewritten);
                    if depth.contains_key(&next) {
                        continue;
                    }
                    if visited >= MAX_VISITED {
                        return None;
                    }
                    visited += 1;
                    parent.insert(next.clone(), (cur.clone(), axiom, rewritten.clone()));
                    depth.insert(next.clone(), d);
                    if same(&next, after) {
                        // reconstruct
                        let mut chain = Vec::<ChainStep>::new();
                        let mut node = after.clone();
                        while let Some((from, ax, rw)) = parent.remove(&node) {
                            if same(&from, &node) {
                                break;
                            }
                            chain.push(ChainStep { axiom: ax, from: from.clone(), to: node.clone() });
                            node = from;
                        }
                        chain.reverse();
                        return Some(chain);
                    }
                    queue.push_back(next);
                }
            }
        }
    }
    None
}
