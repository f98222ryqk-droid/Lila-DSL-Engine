//! VDP term syntax mapping.
//!
//! SOUL and the Value Dependence Prover (vdp.ts) share ONE term language so
//! the proof traces the engine emits are directly checkable by the prover:
//!
//!   egglog (this engine)          vdp.ts (prover)
//!   (Add x y)                 ↔   (add64 X Y)
//!   (Mul x (Const 2))         ↔   (mul64 X (c64:2))
//!   (Arg 0)                   ↔   (a0/w64)          — function argument #0
//!   (Icmp "slt" x y)          ↔   (icmp64:slt X Y)
//!   (Sel c t f)               ↔   (sel64 C T F)
//!
//! Constants are two's-complement mod 2^w in vdp syntax ((c64:8)) — the same
//! normalization constTerm() applies in vdp.ts.

use crate::job::Node;

pub fn u64_of(v: &str, w: u32) -> u64 {
    let m: u64 = if w >= 64 { u64::MAX } else { (1u64 << w) - 1 };
    match v.parse::<i64>() {
        Ok(x) => (x as u64) & m,
        Err(_) => match v.parse::<u64>() {
            Ok(x) => x & m,
            Err(_) => 0,
        },
    }
}

/// i64 literal text for an egglog (Const …) — two's complement
pub fn i64_text(v: u64) -> String {
    (v as i64).to_string()
}

/// VDP term string of a tree at width w
pub fn to_vdp(n: &Node, w: u32) -> String {
    let wu = w as u64;
    match n {
        Node::Arg { idx } => format!("(a{}/w{})", idx, w),
        Node::Const { v } => {
            let m: u64 = if w >= 64 { u64::MAX } else { (1u64 << w) - 1 };
            let val = match v.parse::<i64>() {
                Ok(x) => (x as u64) & m,
                Err(_) => v.parse::<u64>().unwrap_or(0) & m,
            };
            format!("(c{}:{})", w, val)
        }
        Node::Add { kids } => format!("(add{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::Sub { kids } => format!("(sub{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::Mul { kids } => format!("(mul{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::Shl { kids } => format!("(shl{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::LShr { kids } => format!("(lshr{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::AShr { kids } => format!("(ashr{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::And { kids } => format!("(and{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::Or { kids } => format!("(or{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::Xor { kids } => format!("(xor{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::Icmp { pred, kids } => {
            format!("(icmp{}:{} {} {})", w, pred, to_vdp(&kids.0, w), to_vdp(&kids.1, w))
        }
        Node::Sel { kids } => format!(
            "(sel{} {} {} {})",
            w,
            to_vdp(&kids.0, w),
            to_vdp(&kids.1, w),
            to_vdp(&kids.2, w)
        ),
        // v2.11 — udiv64/sdiv64/urem64/srem64: the VDP prover's foldInt
        // (static/vdp.ts) already speaks these; the poison cases (÷0,
        // INT_MIN/−1) stay symbolic there, same as the oracle stays None.
        Node::UDiv { kids } => format!("(udiv{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::SDiv { kids } => format!("(sdiv{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::URem { kids } => format!("(urem{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::SRem { kids } => format!("(srem{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        // v2.27 — the alien intrinsics' VDP syntax: (cttzW X) etc. The TS
        // prover (soul-proof.ts) speaks the same five names from this round.
        Node::Cttz { kids } => format!("(cttz{} {})", w, to_vdp(kids, w)),
        Node::Ctlz { kids } => format!("(ctlz{} {})", w, to_vdp(kids, w)),
        Node::Ctpop { kids } => format!("(ctpop{} {})", w, to_vdp(kids, w)),
        Node::ClMul { kids } => format!("(clmul{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
        Node::Ovf { kids } => format!("(ovf{} {} {})", w, to_vdp(&kids.0, w), to_vdp(&kids.1, w)),
    }
}
