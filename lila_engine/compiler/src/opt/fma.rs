//! ============================================================================
//! v93 slice 6 — AUTO-FMA: `mul` followed by `add`/`sub` -> OP_FMA_F32 (0xE6)
//! ============================================================================
//!
//! OFF BY DEFAULT. Nothing runs unless the build sets `LILA_AUTO_FMA=1`
//! (`lilac build --auto-fma` sets it for that build only). With the flag off
//! this module is never called and the emitted bytes are the bytes this tree
//! emitted before the slice.
//!
//! ## Why only constant sites fuse
//!
//! A fused multiply-add rounds ONCE; `mul` then `add` rounds twice. The two
//! results differ whenever the exact product needs more than 24 bits of
//! mantissa. A compiler pass cannot prove that they agree for values it does
//! not know, so this pass does the one thing it can prove: at each candidate
//! site whose three inputs are COMPILE-TIME CONSTANTS it evaluates
//!   two-step  = fl(fl(a*b) + c)
//!   fused     = fl(a*b + c)          (one rounding)
//! and fuses ONLY when the two bit patterns are equal. Every other candidate
//! (a dynamic operand) is counted as SKIPPED and left exactly as it was.
//!
//! So a run reports e.g. `fused=0 skipped=12` on a cart that only multiplies
//! runtime values, and `fused=1 skipped=1` on the gate's proof cart.
//!
//! ## Ordering law
//!
//! The stack order is fixed by the opcode: `PUSH a, PUSH b, PUSH c, FMA`
//! computes fl(a*b + c). The rewrite keeps the original three pushes (they
//! are already in that order: two before the MUL, one after it) and replaces
//! `MUL ... ADD` with `FMA` — operands never move across control flow.
//!
//! A window is skipped when a jump target could land inside it, so the
//! rewrite can never retarget a branch.

use crate::codegen::{
    Code, Instr, OP_F32_ADD, OP_F32_SUB, OP_F32_MUL, OP_FMA_F32, OP_PUSH_POOL, OP_PUSH_S8,
};

/// The per-build switch. `lilac build --auto-fma` sets this env var for the
/// child process only; a plain build leaves it unset.
pub const ENV: &str = "LILA_AUTO_FMA";

#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
pub struct FmaReport {
    /// sites replaced by OP_FMA_F32 (proved bit-equal at compile time)
    pub fused: usize,
    /// candidate sites left untouched (operands not provable, or bits differ)
    pub skipped: usize,
}

pub fn enabled() -> bool {
    match std::env::var(ENV) {
        Ok(v) => v == "1" || v == "true" || v == "yes",
        Err(_) => false,
    }
}

/// The constant a push instruction carries, if it is a push at all.
fn const_of(ins: &Instr, pool: &[i32]) -> Option<u32> {
    match ins.op {
        OP_PUSH_S8 => Some(ins.a as u32),
        OP_PUSH_POOL => pool.get(ins.a as usize).map(|v| *v as u32),
        _ => None,
    }
}

/// Ops that can move control flow. Used only to protect a window from being a
/// jump target: every one of them adds its (already-resolved) target and its
/// own index to the protected set.
fn is_control_flow(op: u16) -> bool {
    matches!(
        op,
        0x2C | 0x2D | 0x2E | 0x2F | 0x30 | 0x3C | 0x3D | 0x4B | 0x4C | 0x7B | 0x7C
            | 0xB8 | 0xB9 | 0xBA | 0x0F // JMP JZ JNZ FOR_BGN FOR_ADV RET CALL_FN FOR_MASK_* PL_FOR_* TRY*
    )
}

/// Relative-offset ops whose target is `idx + rel` (and, defensively,
/// `idx + rel + 1`).
fn jump_rel(op: u16) -> bool {
    matches!(op, 0x2C | 0x2D | 0x2E | 0x2F | 0x30 | 0x4B | 0x4C | 0x7B | 0x7C | 0xB8)
}

pub fn rewrite(code: &mut Code) -> FmaReport {
    let mut report = FmaReport::default();

    // Protect every jump target (a conservative two-wide window per branch).
    let mut protected = vec![false; code.instrs.len() + 3];
    for (i, ins) in code.instrs.iter().enumerate() {
        if is_control_flow(ins.op) {
            protected[i] = true;
            if jump_rel(ins.op) {
                let t = i as i64 + ins.a as i64;
                for d in 0..=1i64 {
                    let p = t + d;
                    if p >= 0 && (p as usize) < protected.len() {
                        protected[p as usize] = true;
                    }
                }
            }
        }
    }

    let pool = code.pool.clone();
    let mut out: Vec<Instr> = Vec::with_capacity(code.instrs.len());
    let src = std::mem::take(&mut code.instrs);
    let n = src.len();
    let mut i = 0usize;
    while i < n {
        // A candidate shape is: ... MUL, PUSH c, ADD|SUB
        let cand_shape = i + 2 < n
            && src[i].op == OP_F32_MUL
            && (src[i + 1].op == OP_PUSH_S8 || src[i + 1].op == OP_PUSH_POOL)
            && (src[i + 2].op == OP_F32_ADD || src[i + 2].op == OP_F32_SUB);
        if cand_shape {
            let is_sub = src[i + 2].op == OP_F32_SUB;
            // The two multiplicand pushes are the two instructions before MUL.
            let all_const = i >= 2
                && (src[i - 1].op == OP_PUSH_S8 || src[i - 1].op == OP_PUSH_POOL)
                && (src[i - 2].op == OP_PUSH_S8 || src[i - 2].op == OP_PUSH_POOL);
            if all_const && !(i - 2..=i + 2).any(|k| protected[k]) {
                let a = const_of(&src[i - 2], &pool).unwrap();
                let b = const_of(&src[i - 1], &pool).unwrap();
                let c = const_of(&src[i + 1], &pool).unwrap();
                let (two_step, fused) = two_step_and_fused(a, b, c, is_sub);
                if two_step == fused {
                    // Same bits: keep the three pushes, swap MUL+ADD for FMA.
                    out.push(src[i - 2].clone());
                    out.push(src[i - 1].clone());
                    out.push(src[i + 1].clone());
                    out.push(Instr { op: OP_FMA_F32, a: 0, b: 0, c: 0, extra: Vec::new() });
                    report.fused += 1;
                    i += 3;
                    continue;
                }
                // Different bits: leave the two-step code exactly as it was.
                report.skipped += 1;
            } else {
                // a real mul-add site, but the inputs are not compile-time
                // constants (or a branch could land inside it) — cannot prove
                // bit equality, so it stays two-step.
                report.skipped += 1;
            }
        }
        out.push(src[i].clone());
        i += 1;
    }
    code.instrs = out;
    report
}

/// The two answers, in raw bits: two-step (two roundings) and fused (one).
/// `mul_sub` means the ADD slot is a SUB, so the value is fl(a*b - c).
pub fn two_step_and_fused(a_bits: u32, b_bits: u32, c_bits: u32, mul_sub: bool) -> (u32, u32) {
    let a = f32::from_bits(a_bits);
    let b = f32::from_bits(b_bits);
    let c = f32::from_bits(c_bits);
    let two_step = if mul_sub { (a * b) - c } else { (a * b) + c };
    // `mul_add` is the fused form: one rounding step (LLVM fma).
    let fused = if mul_sub { a.mul_add(b, -c) } else { a.mul_add(b, c) };
    (two_step.to_bits(), fused.to_bits())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::opt::fma::FmaReport;

    fn push(v: i32) -> Instr {
        Instr { op: OP_PUSH_S8, a: v, b: 0, c: 0, extra: Vec::new() }
    }

    fn op(op: u16) -> Instr {
        Instr { op, a: 0, b: 0, c: 0, extra: Vec::new() }
    }

    fn code_with(seq: Vec<Instr>) -> Code {
        Code { instrs: seq, pool: Vec::new(), fns: Vec::new() }
    }

    /// A triple where fusing CHANGES the result: three and 1+2^-23 times
    /// three, minus three. Two-step rounds the product to 3 + 2 ulp, the
    /// fused form keeps the exact 3 + 1.5 ulp remnant.
    const DIFF: (u32, u32, u32) = (0x4040_0000, 0x3F80_0001, 0xC040_0000);
    /// A triple where fusing keeps the same bits.
    const SAME: (u32, u32, u32) = (0x2AAE_913D, 0x7A4E_9E14, 0x30D4_5872);

    fn seq_for(t: (u32, u32, u32)) -> Vec<Instr> {
        // the wire shape: PUSH a, PUSH b, MUL, PUSH c, ADD
        vec![
            push(t.0 as i32),
            push(t.1 as i32),
            op(OP_F32_MUL),
            push(t.2 as i32),
            op(OP_F32_ADD),
        ]
    }

    #[test]
    fn fma_pairs_differ_for_the_witness() {
        let (ts, fu) = two_step_and_fused(DIFF.0, DIFF.1, DIFF.2, false);
        assert_ne!(ts, fu, "the witness must differ, otherwise the gate proves nothing");
        let (ts2, fu2) = two_step_and_fused(SAME.0, SAME.1, SAME.2, false);
        assert_eq!(ts2, fu2, "the equal pair must agree");
    }

    #[test]
    fn fma_pass_fuses_equal_and_skips_differ() {
        let mut c = code_with(seq_for(DIFF));
        let r = rewrite(&mut c);
        assert_eq!(r, FmaReport { fused: 0, skipped: 1 });
        assert!(!c.instrs.iter().any(|i| i.op == OP_FMA_F32));

        let mut c2 = code_with(seq_for(SAME));
        let r2 = rewrite(&mut c2);
        assert_eq!(r2, FmaReport { fused: 1, skipped: 0 });
        assert!(c2.instrs.iter().any(|i| i.op == OP_FMA_F32));
        println!("fma pass: fused={} skipped={} (diff witness 0x{:08X} -> 0x{:08X})", r2.fused, r2.skipped, DIFF.0, two_step_and_fused(DIFF.0, DIFF.1, DIFF.2, false).0);
    }

    #[test]
    fn fma_pass_leaves_zero_dynamic_sites_alone() {
        // two DYNAMIC operands (LD_LOCAL, not a push) -> not provable
        let mut c = code_with(vec![
            op(0x03),
            op(0x03),
            op(OP_F32_MUL),
            push(0),
            op(OP_F32_ADD),
        ]);
        let r = rewrite(&mut c);
        assert_eq!(r.fused, 0);
        assert_eq!(r.skipped, 1, "a dynamic mul-add is a candidate the pass declines");
        assert!(!c.instrs.iter().any(|i| i.op == OP_FMA_F32));
    }

    /// The gate reads these counts: one equal window fuses, one differing
    /// window is skipped, and the exact witness that differs is printed.
    #[test]
    fn fma_pass_report_counts() {
        let mut seq = seq_for(SAME);
        seq.extend(seq_for(DIFF));
        let mut c = code_with(seq);
        let r = rewrite(&mut c);
        let (ts, fu) = two_step_and_fused(DIFF.0, DIFF.1, DIFF.2, false);
        println!(
            "fma pass: fused={} skipped={} diff_witness=(a=0x{:08X},b=0x{:08X},c=0x{:08X}) two_step=0x{:08X} fused_bits=0x{:08X}",
            r.fused, r.skipped, DIFF.0, DIFF.1, DIFF.2, ts, fu
        );
        assert_eq!(r, FmaReport { fused: 1, skipped: 1 });
    }

    /// With the flag off the pass is not even called; this pins the default.
    #[test]
    fn fma_pass_is_off_by_default() {
        std::env::remove_var(ENV);
        assert!(!enabled());
        std::env::set_var(ENV, "1");
        assert!(enabled());
        std::env::remove_var(ENV);
    }
}
