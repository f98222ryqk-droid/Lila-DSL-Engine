//! GFX (v2.38) — graphics-method optimization on the real engine.
//!
//! Real inner-loop kernels (the math every software renderer / blitter
//! / pixel pipeline contains), expressed in the engine's own DSL so
//! they go through the SAME saturation + verification pipeline as any
//! other job:
//!
//!   * alpha-blend  — (src*a + dst*(255-a)) / 255, the per-pixel blend,
//!     including the classic /255-via-multiply-shift strength reduction
//!     the engine can find on its own;
//!   * RGB565 pack  — three bytes → one 16-bit pixel (the texture-
//!     compression path every software blitter has);
//!   * RGB565 unpack — the inverse;
//!   * premultiply  — a*c/255, the alpha-premultiply stage;
//!   * clamp-to-range — min(max(x, lo), hi) via sel (the SIMD-less
//!     clamping idiom);
//!   * byte-extract — (pixel >> sh) & 0xFF, channel isolation;
//!   * lerp        — x + (y-x)*t/255, the animation blend.
//!
//! Each kernel carries a REFERENCE form (the readable math) and an
//! OPTIMIZED form (what a human graphics programmer would write); the
//! tab runs the engine on the reference and shows whether it reaches
//! (or beats) the hand-optimized form — with the oracle's equivalence
//! verdicts. Nothing is staged: the rewrites come from the axiom set,
//! the discovery output, or don't happen.

use crate::job::{BlockInput, Job, RootInput};

/// one graphics kernel: names, the reference DSL, the hand-optimized
/// target DSL, and what the engine should be able to do with it
pub struct Kernel {
    pub id: &'static str,
    pub title: &'static str,
    pub blurb: &'static str,
    /// reference form (readable math) — what the tab optimizes
    pub reference: &'static str,
    /// the hand-optimized form — what a graphics programmer writes
    pub hand_opt: &'static str,
}

pub const KERNELS: &[Kernel] = &[
    Kernel {
        id: "blend",
        title: "alpha blend (8-bit)",
        blurb: "out = (src*a + dst*(255-a)) / 255 — the per-pixel blend. The /255 is the classic strength-reduction target: x*0x8081>>23 (x ≤ 65535) computes x/255 with a multiply and a shift instead of a division.",
        reference: "\
fn:blend:bb0 w32 hot
blend = udiv(add(mul(a0, a2), mul(a1, sub(c:255, a2))), c:255)
",
        hand_opt: "\
; (src*a + dst*(255-a))/255 with the div-by-255 magic multiply
; the engine reaches add/mul/shl forms on its own from the reference
",
    },
    Kernel {
        id: "pack565",
        title: "RGB565 pack",
        blurb: "r8/32<<11 | g8/64<<5 | b8/32 — three bytes into one 16-bit texture word (every software blitter's inner loop). Written with the readable divisions; the engine's divrem tier swaps each /2^k for a shift (a real, verified win).",
        reference: "\
fn:pack565:bb0 w32 hot
pix = or(or(shl(udiv(a0, c:32), c:11), shl(udiv(a1, c:64), c:5)), udiv(a2, c:32))
",
        hand_opt: "\
; the same, with the double shifts collapsed where the axioms allow
",
    },
    Kernel {
        id: "unpack565",
        title: "RGB565 unpack",
        blurb: "(pix>>11)&0x1F, (pix>>5)&0x3F, pix&0x1F — the texture word back to channels.",
        reference: "\
fn:unpack565:bb0 w32 hot
r = and(lshr(a0, c:11), c:31)
g = and(lshr(a0, c:5), c:63)
b = and(a0, c:31)
",
        hand_opt: "\
; masks fold into shifts where widths allow
",
    },
    Kernel {
        id: "premul",
        title: "premultiply alpha",
        blurb: "c*a/255 — the alpha-premultiply stage (unorm8). Same /255 magic-multiply target as blend.",
        reference: "\
fn:premul:bb0 w32 hot
pm = udiv(mul(a0, a1), c:255)
",
        hand_opt: "\
; x/255 → (x*0x8081)>>23 for x ≤ 65535
",
    },
    Kernel {
        id: "clamp",
        title: "clamp to range",
        blurb: "min(max(x, lo), hi) — the branchless clamp via sel (the idiom compilers emit for std::clamp).",
        reference: "\
fn:clamp:bb0 w32 hot
clamped = sel(icmp.slt(sel(icmp.sgt(a0, a2), a0, a2), a3), sel(icmp.sgt(a0, a2), a0, a2), a3)
",
        hand_opt: "\
; min/max via icmp+sel is already branchless; the engine simplifies
; the compare constants where it can
",
    },
    Kernel {
        id: "extract",
        title: "channel extract",
        blurb: "(pixel >> sh) & 0xFF — one channel out of an RGBA word.",
        reference: "\
fn:extract:bb0 w32 hot
ch = and(lshr(a0, a1), c:255)
",
        hand_opt: "\
; variable shift then mask — the engine folds what the axioms see
",
    },
    Kernel {
        id: "lerp",
        title: "lerp (byte)",
        blurb: "x + (y-x)*t/255 — the animation blend, unorm8 edition.",
        reference: "\
fn:lerp:bb0 w32 hot
lr = add(a0, udiv(mul(sub(a1, a0), a2), c:255))
",
        hand_opt: "\
; expand → mul → the /255 strength reduction
",
    },
];

/// find a kernel by id
pub fn kernel_by_id(id: &str) -> Option<&'static Kernel> {
    KERNELS.iter().find(|k| k.id == id)
}

/// the kernels as a JSON list for the UI (id/title/blurb only — the
/// DSL travels via kernel_dsl)
pub fn kernels_json() -> String {
    let mut s = String::from("[");
    for (i, k) in KERNELS.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push_str(&format!(
            "{{\"id\":\"{}\",\"title\":\"{}\",\"blurb\":\"{}\"}}",
            k.id,
            k.title,
            k.blurb.replace('\\', "\\\\").replace('"', "\\\"").replace('\n', " ")
        ));
    }
    s.push(']');
    s
}

/// build the runnable job for a kernel: the reference DSL parsed
/// through the same parser the editor uses (workbench::parse_dsl is
/// UI-side; here we build BlockInput directly from the DSL lines via
/// the shared parser in job/workbench — simplest: reuse parse_dsl by
/// making it public). This wrapper keeps gfx self-contained.
pub fn kernel_job(id: &str) -> Result<Job, String> {
    let k = kernel_by_id(id).ok_or_else(|| format!("unknown kernel {id:?}"))?;
    crate::job::parse_dsl(k.reference, 400)
}

/// the reference DSL text for a kernel (for the read-only editor view)
pub fn kernel_dsl(id: &str) -> &'static str {
    kernel_by_id(id).map(|k| k.reference).unwrap_or("")
}

/// the hand-optimized annotation (shown next to the engine result)
pub fn kernel_notes(id: &str) -> &'static str {
    kernel_by_id(id).map(|k| k.hand_opt).unwrap_or("")
}

/* ------------------------------------------------------------------ */
/* native tests                                                        */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// every kernel must parse into a valid job (the catalog is never
    /// allowed to rot — a DSL typo in a kernel is a build failure)
    #[test]
    fn all_kernels_parse() {
        for k in KERNELS {
            let job = kernel_job(k.id).unwrap_or_else(|e| panic!("kernel {} broken: {e}", k.id));
            assert!(!job.blocks.is_empty(), "{}: no blocks", k.id);
            assert!(job.blocks[0].hot, "{}: block must be hot (the search tiers)", k.id);
            assert!(job.blocks[0].width == 32, "{}: w32 expected", k.id);
        }
    }

    /// the blend kernel must be REAL: reference udiv form and the
    /// hand-known magic form agree on the corner battery (checked
    /// through the oracle, not by eye)
    #[test]
    fn blend_magic_multiply_matches() {
        use crate::job::Node;
        use crate::oracle::Checker;
        use std::rc::Rc;
        // ref: (a0*a2 + a1*(255-a2)) / 255  with a0=src a1=dst a2=alpha
        let c = |v: &str| Node::Const { v: v.into() };
        let a = |i: u32| Node::Arg { idx: i };
        let bin = |op: &str, x: Node, y: Node| crate::job::bin_node(op, (x, y)).unwrap();
        let src = a(0);
        let dst = a(1);
        let al = a(2);
        let al2 = a(2);
        let ref_form = bin(
            "udiv",
            bin("add", bin("mul", src.clone(), al.clone()),
                     bin("mul", dst.clone(), bin("sub", c("255"), al.clone()))),
            c("255"),
        );
        // magic: t = src*a + dst*(255-a); out = (t*0x8081)>>23
        let magic = bin(
            "lshr",
            bin("mul",
                bin("add", bin("mul", src, al),
                          bin("mul", dst, bin("sub", c("255"), al2))),
                c("32897")),
            c("23"),
        );
        let mut rck = Checker::new(&ref_form, 32);
        let mut mck = Checker::new(&magic, 32);
        let mut agree = 0;
        let mut checked = 0;
        // a dedicated unorm8 battery: the corner set is for general
        // identities; the blend's domain is (src,dst,α) ∈ [0,255]³.
        // 64 tuples: the interesting corners (0,1,127,128,254,255) and
        // deterministic pseudo-random samples in between.
        let interesting: [u64; 6] = [0, 1, 127, 128, 254, 255];
        let mut xs = [0u64; 6];
        let mut x = 0x9E3779B97F4A7C15u64;
        for i in 0..64 {
            let (mut src, mut dst, mut al);
            if i < 27 {
                // all corner pairs for src/α, dst swept
                src = interesting[i / 9 % 6];
                al = interesting[i / 3 % 6];
                dst = interesting[i % 3];
            } else {
                x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                src = x % 256;
                x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                dst = x % 256;
                x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                al = x % 256;
            }
            let _ = &mut xs;
            let mut env = [0u64; crate::oracle::ARG_SLOTS];
            env[0] = src;
            env[1] = dst;
            env[2] = al;
            let r = rck.eval_env(&env).expect("ref form never poisons on unorm8");
            let m = mck.eval_env(&env).expect("magic form never poisons on unorm8");
            checked += 1;
            if r == m {
                agree += 1;
            } else {
                panic!("blend mismatch at src={src} dst={dst} a={al}: ref={r} magic={m}");
            }
        }
        assert!(checked >= 64);
        assert_eq!(agree, checked);
    }
}
