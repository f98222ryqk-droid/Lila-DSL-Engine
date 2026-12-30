//! Slice E10.3b — range-narrowed storage planning for Q32.32 values.
//!
//! The planner computes the inclusive raw-value range of every Q32.32 SSA
//! register and every Q32.32 global/field storage slot in a verified
//! `lila_ssa::Module`, then picks the narrowest standard signed/unsigned
//! integer width (`8`, `16`, `32`, `64` bits) that provably holds the whole
//! range. A slot stays 64-bit whenever the range cannot be proven to fit a
//! narrower width. Unknown instructions, calls with possible side effects,
//! cyclic/unresolved ranges and unsupported operations widen conservatively
//! to the full signed i64 raw range.
//!
//! This is a standalone analysis/planning library for future IR lowering. It
//! is not called by `run_opt_passes`, codegen, AOT, or the default build, so
//! shipped cart bytes and golden hashes are unchanged. `q32_fast.zig` is also
//! not imported or wired here.
//!
//! Soundness notes:
//!   * Q32.32 arithmetic is modeled with saturating i64 add/sub and RNE
//!     mul/div matching the F5b/E10.3a contracts; overflow widens to full.
//!   * A Q32.32 storage slot starts at the supplied initial range (zero when
//!     omitted), joins every store value in the module, and joins values read
//!     back through loads to a monotone fixpoint.
//!   * Any `Call`, `Builtin`, `Native` or `DrawQ` in the module can modify
//!     storage indirectly, so every Q32.32 storage slot is widened to full in
//!     that module. Call results typed Q32.32 are also full range.
//!   * Round-trip exactness is defined by `StorageWidth::pack`: truncate to
//!     the width (zero-extend unsigned, sign-extend signed). A value outside
//!     the planned range is never stored in the narrowed slot.

use std::collections::HashMap;

use crate::lila_ssa::{ConstVal, InstKind, IntOp, Module, Reg, SsaTy};

/// Inclusive signed raw Q32.32 range. `lo <= hi` always holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Range {
    pub lo: i64,
    pub hi: i64,
}

impl Range {
    pub const fn full() -> Range {
        Range { lo: i64::MIN, hi: i64::MAX }
    }
    pub const fn point(v: i64) -> Range {
        Range { lo: v, hi: v }
    }
    pub fn join(self, other: Range) -> Range {
        Range { lo: self.lo.min(other.lo), hi: self.hi.max(other.hi) }
    }
    pub fn contains(self, v: i64) -> bool {
        v >= self.lo && v <= self.hi
    }
    pub fn is_point(self) -> bool {
        self.lo == self.hi
    }
}

/// Narrowest standard integer width that holds a raw Q32.32 range.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StorageWidth {
    pub bits: u8,
    pub signed: bool,
}

impl StorageWidth {
    /// Pick the narrowest width among 8/16/32/64 bits. Nonnegative ranges use
    /// unsigned storage when it is the same or narrower; negative ranges use
    /// signed storage. After a range is chosen, narrower widths are rejected.
    pub fn for_range(r: Range) -> StorageWidth {
        if r.lo >= 0 {
            let hi = r.hi as u64;
            for bits in [8u8, 16, 32, 64] {
                let max = if bits == 64 { u64::MAX } else { (1u64 << bits) - 1 };
                if hi <= max {
                    return StorageWidth { bits, signed: false };
                }
            }
        }
        for bits in [8u8, 16, 32, 64] {
            let (min, max) = if bits == 64 {
                (i64::MIN, i64::MAX)
            } else {
                let p = 1i64 << (bits - 1);
                (-p, p - 1)
            };
            if r.lo >= min && r.hi <= max {
                return StorageWidth { bits, signed: true };
            }
        }
        StorageWidth { bits: 64, signed: true }
    }

    pub fn bytes(self) -> u8 {
        self.bits / 8
    }

    pub fn fits(self, v: i64) -> bool {
        if self.signed {
            if self.bits >= 64 {
                return true;
            }
            let p = 1i64 << (self.bits - 1);
            v >= -p && v <= p - 1
        } else {
            if v < 0 {
                return false;
            }
            if self.bits >= 64 {
                return true;
            }
            (v as u64) <= (1u64 << self.bits) - 1
        }
    }

    /// Simulate a store-and-load round trip at this width.
    pub fn pack(self, v: i64) -> i64 {
        if self.signed {
            if self.bits >= 64 {
                v
            } else {
                let shift = 64 - self.bits as u32;
                (v << shift) >> shift
            }
        } else if self.bits >= 64 {
            v
        } else {
            let mask = (1u64 << self.bits) - 1;
            ((v as u64) & mask) as i64
        }
    }

    pub fn roundtrip(self, v: i64) -> bool {
        self.fits(v) && self.pack(v) == v
    }
}

fn sat_range(lo: i128, hi: i128) -> Range {
    if lo < i64::MIN as i128 || hi > i64::MAX as i128 {
        Range::full()
    } else {
        Range { lo: lo as i64, hi: hi as i64 }
    }
}

fn floor_div(a: i128, b: i128) -> i128 {
    debug_assert!(b != 0);
    let q = a / b;
    let r = a % b;
    if r != 0 && ((r < 0) != (b < 0)) {
        q - 1
    } else {
        q
    }
}

fn ceil_div(a: i128, b: i128) -> i128 {
    -floor_div(-a, b)
}

fn abs_u128(v: i128) -> u128 {
    if v < 0 {
        (-v) as u128
    } else {
        v as u128
    }
}

fn apply_sign(qmag: u128, negative: bool) -> i64 {
    if negative {
        if qmag >= (1u128 << 63) {
            i64::MIN
        } else {
            -(qmag as i64)
        }
    } else if qmag > i64::MAX as u128 {
        i64::MAX
    } else {
        qmag as i64
    }
}

/// Exact Q32.32 multiply reference: RNE on magnitude, saturating.
pub fn q32_mul_ref(a: i64, b: i64) -> i64 {
    let neg = (a < 0) != (b < 0);
    let mag = abs_u128(a as i128) * abs_u128(b as i128);
    let mut q = mag >> 32;
    let rem = mag & ((1u128 << 32) - 1);
    let half = 1u128 << 31;
    if rem > half || (rem == half && (q & 1) != 0) {
        q += 1;
    }
    apply_sign(q, neg)
}

/// Exact Q32.32 divide reference: RNE on magnitude, b == 0 -> 0, saturating.
pub fn q32_div_ref(a: i64, b: i64) -> i64 {
    if a == 0 || b == 0 {
        return 0;
    }
    let neg = (a < 0) != (b < 0);
    let n = abs_u128(a as i128) << 32;
    let d = abs_u128(b as i128);
    let mut q = n / d;
    let rem = n % d;
    if rem * 2 > d || (rem * 2 == d && (q & 1) != 0) {
        q += 1;
    }
    apply_sign(q, neg)
}

fn scalar_int_bin(op: IntOp, a: i64, b: i64) -> Range {
    let v = match op {
        IntOp::Add => a.saturating_add(b),
        IntOp::Sub => a.saturating_sub(b),
        IntOp::Mul => q32_mul_ref(a, b),
        IntOp::Div => q32_div_ref(a, b),
        _ => return Range::full(),
    };
    Range::point(v)
}

/// Inclusive interval transfer function for Q32.32 integer ops. Unknown ops
/// widen to full. Point intervals evaluate the exact saturating/RNE reference.
pub fn interval_int_bin(op: IntOp, a: Range, b: Range) -> Range {
    if a.is_point() && b.is_point() {
        return scalar_int_bin(op, a.lo, b.lo);
    }
    match op {
        IntOp::Add => sat_range(a.lo as i128 + b.lo as i128, a.hi as i128 + b.hi as i128),
        IntOp::Sub => sat_range(a.lo as i128 - b.hi as i128, a.hi as i128 - b.lo as i128),
        IntOp::Mul => {
            let scale = 1i128 << 32;
            let corners = [
                a.lo as i128 * b.lo as i128,
                a.lo as i128 * b.hi as i128,
                a.hi as i128 * b.lo as i128,
                a.hi as i128 * b.hi as i128,
            ];
            let pmin = *corners.iter().min().unwrap();
            let pmax = *corners.iter().max().unwrap();
            // RNE error is at most half a raw unit; keep one unit of margin.
            sat_range(floor_div(pmin, scale) - 1, ceil_div(pmax, scale) + 1)
        }
        IntOp::Div => {
            if b.lo <= 0 && b.hi >= 0 {
                return Range::full();
            }
            let mut lo = i128::MAX;
            let mut hi = i128::MIN;
            for av in [a.lo as i128, a.hi as i128] {
                for bv in [b.lo as i128, b.hi as i128] {
                    if bv == 0 {
                        return Range::full();
                    }
                    let num = av << 32;
                    lo = lo.min(floor_div(num, bv));
                    hi = hi.max(ceil_div(num, bv));
                }
            }
            sat_range(lo - 1, hi + 1)
        }
        _ => Range::full(),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RegPlan {
    pub func: usize,
    pub reg: Reg,
    pub range: Range,
    pub width: StorageWidth,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SlotPlan {
    pub tf: u32,
    pub range: Range,
    pub width: StorageWidth,
}

impl SlotPlan {
    pub fn bytes_before(self) -> usize {
        8
    }
    pub fn bytes_after(self) -> usize {
        self.width.bytes() as usize
    }
    pub fn bytes_saved(self) -> usize {
        self.bytes_before().saturating_sub(self.bytes_after())
    }
}

#[derive(Debug, Clone)]
pub struct Plan {
    pub regs: Vec<RegPlan>,
    pub slots: Vec<SlotPlan>,
    pub iterations: usize,
    pub converged: bool,
}

impl Plan {
    pub fn reg(&self, func: usize, reg: Reg) -> Option<&RegPlan> {
        self.regs.iter().find(|r| r.func == func && r.reg == reg)
    }
    pub fn slot(&self, tf: u32) -> Option<&SlotPlan> {
        self.slots.iter().find(|s| s.tf == tf)
    }
    pub fn bytes_before(&self) -> usize {
        self.slots.iter().map(|s| s.bytes_before()).sum()
    }
    pub fn bytes_after(&self) -> usize {
        self.slots.iter().map(|s| s.bytes_after()).sum()
    }
    pub fn saved_bytes(&self) -> usize {
        self.slots.iter().map(|s| s.bytes_saved()).sum()
    }
}

fn join_into(map: &mut HashMap<u32, Range>, key: u32, r: Range) -> bool {
    match map.get(&key).copied() {
        Some(old) => {
            let new = old.join(r);
            if new != old {
                map.insert(key, new);
                true
            } else {
                false
            }
        }
        None => {
            map.insert(key, r);
            true
        }
    }
}

/// Plan with zero-initialized Q32.32 storage slots.
pub fn plan_module(module: &Module) -> Plan {
    plan_module_with_initial(module, &HashMap::new())
}

/// Plan with explicit initial ranges for Q32.32 storage slots. Slots absent
/// from `initial` start at raw zero (`Range::point(0)`).
pub fn plan_module_with_initial(module: &Module, initial: &HashMap<u32, Range>) -> Plan {
    let q32_slots: Vec<u32> = module
        .tf_types
        .iter()
        .enumerate()
        .filter_map(|(i, t)| if *t == SsaTy::Q32_32 { Some(i as u32) } else { None })
        .collect();

    // Any call-like instruction can change storage indirectly. Conservatively
    // widen every Q32.32 storage slot in such a module.
    let clobbers_storage = module.functions.iter().any(|f| {
        f.blocks.iter().any(|b| {
            b.insts.iter().any(|i| {
                matches!(
                    i.kind,
                    InstKind::Call { .. }
                        | InstKind::Builtin { .. }
                        | InstKind::Native { .. }
                        | InstKind::DrawQ { .. }
                )
            })
        })
    });

    let mut slot_ranges: HashMap<u32, Range> = HashMap::new();
    for &tf in &q32_slots {
        let r = if clobbers_storage {
            Range::full()
        } else {
            initial.get(&tf).copied().unwrap_or(Range::point(0))
        };
        slot_ranges.insert(tf, r);
    }

    let mut reg_ranges: Vec<HashMap<u32, Range>> = vec![HashMap::new(); module.functions.len()];
    for (fi, f) in module.functions.iter().enumerate() {
        for (pi, p) in f.params.iter().enumerate() {
            if p.ty == SsaTy::Q32_32 {
                reg_ranges[fi].insert(pi as Reg, Range::full());
            }
        }
    }

    let max_iter = 128usize;
    let mut iterations = 0usize;
    let mut converged = false;
    while iterations < max_iter {
        iterations += 1;
        let mut changed = false;
        for (fi, f) in module.functions.iter().enumerate() {
            for b in &f.blocks {
                for inst in &b.insts {
                    match &inst.kind {
                        InstKind::Phi { incoming } if inst.ty == SsaTy::Q32_32 => {
                            let mut acc: Option<Range> = None;
                            for (_, r) in incoming {
                                if let Some(rr) = reg_ranges[fi].get(r).copied() {
                                    acc = Some(match acc {
                                        Some(a) => a.join(rr),
                                        None => rr,
                                    });
                                }
                            }
                            if let Some(rng) = acc {
                                if join_into(&mut reg_ranges[fi], inst.dst, rng) {
                                    changed = true;
                                }
                            }
                        }
                        InstKind::Const(ConstVal::Q32_32(v)) if inst.ty == SsaTy::Q32_32 => {
                            if join_into(&mut reg_ranges[fi], inst.dst, Range::point(*v)) {
                                changed = true;
                            }
                        }
                        InstKind::IntBin { op, lhs, rhs } if inst.ty == SsaTy::Q32_32 => {
                            let (Some(a), Some(b)) = (
                                reg_ranges[fi].get(lhs).copied(),
                                reg_ranges[fi].get(rhs).copied(),
                            ) else {
                                continue;
                            };
                            let rng = interval_int_bin(*op, a, b);
                            if join_into(&mut reg_ranges[fi], inst.dst, rng) {
                                changed = true;
                            }
                        }
                        InstKind::GlobalLoad { tf } if inst.ty == SsaTy::Q32_32 => {
                            if let Some(sr) = slot_ranges.get(tf).copied() {
                                if join_into(&mut reg_ranges[fi], inst.dst, sr) {
                                    changed = true;
                                }
                            }
                        }
                        InstKind::FieldLoad { tf, .. } if inst.ty == SsaTy::Q32_32 => {
                            if let Some(sr) = slot_ranges.get(tf).copied() {
                                if join_into(&mut reg_ranges[fi], inst.dst, sr) {
                                    changed = true;
                                }
                            }
                        }
                        InstKind::GlobalStore { tf, val } => {
                            if module.tf_types.get(*tf as usize) == Some(&SsaTy::Q32_32) {
                                if let Some(vr) = reg_ranges[fi].get(val).copied() {
                                    if join_into(&mut slot_ranges, *tf, vr) {
                                        changed = true;
                                    }
                                }
                            }
                        }
                        InstKind::FieldStore { tf, val, .. } => {
                            if module.tf_types.get(*tf as usize) == Some(&SsaTy::Q32_32) {
                                if let Some(vr) = reg_ranges[fi].get(val).copied() {
                                    if join_into(&mut slot_ranges, *tf, vr) {
                                        changed = true;
                                    }
                                }
                            }
                        }
                        InstKind::Cast { .. } if inst.ty == SsaTy::Q32_32 => {
                            if join_into(&mut reg_ranges[fi], inst.dst, Range::full()) {
                                changed = true;
                            }
                        }
                        InstKind::Call { .. }
                        | InstKind::Builtin { .. }
                        | InstKind::Native { .. }
                        | InstKind::DrawQ { .. }
                            if inst.ty == SsaTy::Q32_32 =>
                        {
                            if join_into(&mut reg_ranges[fi], inst.dst, Range::full()) {
                                changed = true;
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
        // Make sure every defined Q32.32 register has a range. A cyclic value
        // that never received a seed widens to full here.
        for (fi, f) in module.functions.iter().enumerate() {
            for b in &f.blocks {
                for inst in &b.insts {
                    if inst.ty == SsaTy::Q32_32 && !reg_ranges[fi].contains_key(&inst.dst) {
                        reg_ranges[fi].insert(inst.dst, Range::full());
                        changed = true;
                    }
                }
            }
        }
        if !changed {
            converged = true;
            break;
        }
    }

    if !converged {
        for m in reg_ranges.iter_mut() {
            for r in m.values_mut() {
                *r = Range::full();
            }
        }
        for r in slot_ranges.values_mut() {
            *r = Range::full();
        }
    }

    let mut regs = Vec::new();
    for (fi, f) in module.functions.iter().enumerate() {
        let mut keys: Vec<Reg> = reg_ranges[fi].keys().copied().collect();
        keys.sort_unstable();
        for reg in keys {
            // Include only real Q32_32 params/defs (map should already hold
            // only those).
            let is_q32 = f.params.get(reg as usize).map(|p| p.ty == SsaTy::Q32_32).unwrap_or(false)
                || f.blocks
                    .iter()
                    .any(|b| b.insts.iter().any(|i| i.dst == reg && i.ty == SsaTy::Q32_32));
            if !is_q32 {
                continue;
            }
            let range = reg_ranges[fi][&reg];
            regs.push(RegPlan {
                func: fi,
                reg,
                range,
                width: StorageWidth::for_range(range),
            });
        }
    }

    let mut slots = Vec::new();
    let mut tfs = q32_slots.clone();
    tfs.sort_unstable();
    for tf in tfs {
        let range = slot_ranges[&tf];
        slots.push(SlotPlan {
            tf,
            range,
            width: StorageWidth::for_range(range),
        });
    }

    Plan { regs, slots, iterations, converged }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn widths_are_minimal_and_roundtrip() {
        let cases = [
            (Range::point(0), 8, false),
            (Range::point(200), 8, false),
            (Range::point(-100), 8, true),
            (Range::point(-129), 16, true),
            (Range::point(65535), 16, false),
            (Range::point(65536), 32, false),
            (Range::point(0x8000_0000), 32, false),
            (Range::point(0x1_0000_0000), 64, false),
            (Range::point(-0x8000_0000), 32, true),
            (Range::full(), 64, true),
        ];
        for (r, bits, signed) in cases {
            let w = StorageWidth::for_range(r);
            assert_eq!((w.bits, w.signed), (bits, signed), "range {:?}", r);
            assert!(w.roundtrip(r.lo));
            assert!(w.roundtrip(r.hi));
        }
    }

    #[test]
    fn interval_ops_contain_reference_results() {
        let a = Range { lo: -1000, hi: 2000 };
        let b = Range { lo: -300, hi: 700 };
        for op in [IntOp::Add, IntOp::Sub, IntOp::Mul, IntOp::Div] {
            let out = interval_int_bin(op, a, b);
            for av in [a.lo, -1, 0, 1, a.hi] {
                for bv in [b.lo, -1, 1, b.hi] {
                    let r = match op {
                        IntOp::Add => av.saturating_add(bv),
                        IntOp::Sub => av.saturating_sub(bv),
                        IntOp::Mul => q32_mul_ref(av, bv),
                        IntOp::Div => q32_div_ref(av, bv),
                        _ => unreachable!(),
                    };
                    assert!(out.contains(r), "op {:?} {} {} -> {} not in {:?}", op, av, bv, r, out);
                }
            }
        }
    }

    #[test]
    fn unknown_ops_and_calls_widen() {
        let a = Range { lo: 1, hi: 2 };
        assert_eq!(interval_int_bin(IntOp::And, a, a), Range::full());
        assert_eq!(interval_int_bin(IntOp::Div, a, Range { lo: -1, hi: 1 }), Range::full());
    }
}
