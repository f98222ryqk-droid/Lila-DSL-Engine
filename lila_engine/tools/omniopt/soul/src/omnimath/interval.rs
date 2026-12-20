//! OmniMath·interval — exact interval analysis over f32 value sets (the
//! Rust port of `interval.py`).
//!
//! Bounds are exact rationals (or the ±inf sentinels); `nan` flags whether
//! the value set includes NaN.  The analyzer is CONSERVATIVE: an interval
//! is a superset of every value the expression can produce given the
//! declared input domains.  Rewrite guards are machine-checked against
//! these intervals, which is what makes the guarded bit-exact rewrites
//! sound.

use super::ast::{BinOp, Node, UnOp};
use super::big::{BigInt, Frac};
use std::collections::HashMap;

/// an endpoint: exact rational or ±inf
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Bound {
    Fin(Frac),
    NegInf,
    PosInf,
}

impl Bound {
    pub fn fin(v: i64) -> Bound {
        Bound::Fin(Frac::from_int(v))
    }

    pub fn is_inf(&self) -> bool {
        !matches!(self, Bound::Fin(_))
    }

    pub fn as_fin(&self) -> Option<&Frac> {
        match self {
            Bound::Fin(f) => Some(f),
            _ => None,
        }
    }

    pub fn neg(&self) -> Bound {
        match self {
            Bound::Fin(f) => Bound::Fin(f.neg()),
            Bound::NegInf => Bound::PosInf,
            Bound::PosInf => Bound::NegInf,
        }
    }

    /// total order: NegInf < Fin < PosInf (fin rationals ordered exactly)
    pub fn cmp_b(&self, other: &Bound) -> std::cmp::Ordering {
        use std::cmp::Ordering::*;
        match (self, other) {
            (Bound::NegInf, Bound::NegInf) => Equal,
            (Bound::NegInf, _) => Less,
            (_, Bound::NegInf) => Greater,
            (Bound::PosInf, Bound::PosInf) => Equal,
            (Bound::PosInf, _) => Greater,
            (_, Bound::PosInf) => Less,
            (Bound::Fin(a), Bound::Fin(b)) => a.cmp(b),
        }
    }

    pub fn min(a: &Bound, b: &Bound) -> Bound {
        if a.cmp_b(b) == std::cmp::Ordering::Less {
            a.clone()
        } else {
            b.clone()
        }
    }

    pub fn max(a: &Bound, b: &Bound) -> Bound {
        if a.cmp_b(b) == std::cmp::Ordering::Greater {
            a.clone()
        } else {
            b.clone()
        }
    }
}

/// Interval [lo, hi] over the extended reals + NaN membership flag.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Iv {
    pub lo: Bound,
    pub hi: Bound,
    pub nan: bool,
}

impl Iv {
    pub fn new(lo: Bound, hi: Bound, nan: bool) -> Iv {
        Iv { lo, hi, nan }
    }

    pub fn full() -> Iv {
        Iv { lo: Bound::NegInf, hi: Bound::PosInf, nan: true }
    }

    pub fn finite(&self) -> bool {
        !self.nan && self.lo.as_fin().is_some() && self.hi.as_fin().is_some()
    }

    pub fn strictly_positive(&self) -> bool {
        !self.nan
            && self
                .lo
                .as_fin()
                .map(|f| !f.is_zero() && !f.is_neg())
                .unwrap_or(false)
    }

    pub fn strictly_negative(&self) -> bool {
        !self.nan
            && self
                .hi
                .as_fin()
                .map(|f| f.is_neg())
                .unwrap_or(false)
    }

    pub fn join(&self, other: &Iv) -> Iv {
        Iv {
            lo: Bound::min(&self.lo, &other.lo),
            hi: Bound::max(&self.hi, &other.hi),
            nan: self.nan || other.nan,
        }
    }
}

/// interval endpoint formatting ("+inf"/"-inf"/shortest decimal)
pub fn bound_str(x: &Bound) -> String {
    match x {
        Bound::PosInf => "+inf".into(),
        Bound::NegInf => "-inf".into(),
        Bound::Fin(f) => super::ast::py_repr(super::f32::round_f32(f)),
    }
}

// -- bound helpers ----------------------------------------------------------

/// a + b over bounds; None on inf + (-inf) (whole range + nan)
fn iadd(a: &Bound, b: &Bound) -> Option<Bound> {
    match (a, b) {
        (Bound::PosInf, Bound::NegInf) | (Bound::NegInf, Bound::PosInf) => None,
        (Bound::PosInf, _) | (_, Bound::PosInf) => Some(Bound::PosInf),
        (Bound::NegInf, _) | (_, Bound::NegInf) => Some(Bound::NegInf),
        (Bound::Fin(x), Bound::Fin(y)) => Some(Bound::Fin(x.add(y))),
    }
}

fn isgn(x: &Bound) -> i8 {
    match x {
        Bound::PosInf => 1,
        Bound::NegInf => -1,
        Bound::Fin(f) => {
            if !f.is_zero() && !f.is_neg() {
                1
            } else if f.is_neg() {
                -1
            } else {
                0
            }
        }
    }
}

/// a * b over bounds; None means NaN must be assumed (0 * inf)
fn imul(a: &Bound, b: &Bound) -> Option<Bound> {
    let (sa, sb) = (isgn(a), isgn(b));
    if sa == 0 || sb == 0 {
        if a.is_inf() || b.is_inf() {
            return None; // 0 * inf → nan
        }
        return Some(Bound::fin(0));
    }
    if a.is_inf() || b.is_inf() {
        return Some(if sa * sb > 0 { Bound::PosInf } else { Bound::NegInf });
    }
    let (x, y) = (a.as_fin().unwrap(), b.as_fin().unwrap());
    Some(Bound::Fin(x.mul(y)))
}

/// a / b over bounds, requiring b's interval to exclude 0 (checked by the
/// caller).  None means NaN must be assumed (inf/inf).
fn idiv(a: &Bound, b: &Bound) -> Option<Bound> {
    if a.is_inf() && b.is_inf() {
        return None;
    }
    if b.is_inf() {
        return Some(Bound::fin(0));
    }
    if a.is_inf() {
        return Some(if isgn(a) * isgn(b) > 0 { Bound::PosInf } else { Bound::NegInf });
    }
    let (x, y) = (a.as_fin().unwrap(), b.as_fin().unwrap());
    Some(Bound::Fin(x.div(y)))
}

/// may the value set of iv contain 0 (or NaN)?
pub fn bmay_zero(iv: &Iv) -> bool {
    if iv.nan {
        return true;
    }
    let (lo, hi) = (&iv.lo, &iv.hi);
    if let Some(f) = lo.as_fin() {
        if f.is_zero() {
            return true;
        }
    }
    if let Some(f) = hi.as_fin() {
        if f.is_zero() {
            return true;
        }
    }
    if let Some(lo) = lo.as_fin() {
        if lo.is_neg() {
            return match hi {
                Bound::PosInf => true,
                Bound::Fin(h) => !h.is_neg(),
                Bound::NegInf => false,
            };
        }
    }
    false
}

/// floor(sqrt(v)) as an exact Fraction (v ≥ 0)
pub fn sq_lo(v: &Frac) -> Frac {
    if v.is_zero() || v.is_neg() {
        return Frac::zero();
    }
    let sh: u32 = 70;
    let t = v.n.shl((2 * sh) as i64).divmod(&v.d).0;
    let r = t.isqrt();
    Frac::new(r, BigInt::pow2(sh as usize))
}

/// ceil(sqrt(v)) as an exact Fraction (v ≥ 0)
pub fn sq_hi(v: &Frac) -> Frac {
    if v.is_zero() || v.is_neg() {
        return Frac::zero();
    }
    let sh: u32 = 70;
    let num = v.n.shl((2 * sh) as i64);
    let t = num.divmod(&v.d).0;
    let mut r = t.isqrt();
    // ceil fix: r² < num/den → r+1
    let lhs = r.mul(&r).mul(&v.d);
    if lhs.cmp(&num) == std::cmp::Ordering::Less {
        r = r.add(&BigInt::from_i64(1));
    }
    Frac::new(r, BigInt::pow2(sh as usize))
}

// -- the analyzer -----------------------------------------------------------

pub fn analyze(n: &Node, domains: &HashMap<String, Iv>) -> Iv {
    analyze_d(n, domains, 0)
}

fn analyze_d(n: &Node, domains: &HashMap<String, Iv>, depth: u32) -> Iv {
    if depth > 200 {
        return Iv::full();
    }
    match n {
        Node::Const(bits) => {
            let v = f32::from_bits(*bits) as f64;
            if v.is_nan() {
                return Iv::full();
            }
            if v == super::f32::INF {
                return Iv::new(Bound::PosInf, Bound::PosInf, false);
            }
            if v == super::f32::NINF {
                return Iv::new(Bound::NegInf, Bound::NegInf, false);
            }
            let fr = super::f32::frac_of(v);
            Iv::new(Bound::Fin(fr.clone()), Bound::Fin(fr), false)
        }
        Node::Var(name) => domains
            .get(name)
            .cloned()
            .unwrap_or_else(Iv::full),
        Node::Un(op, a) => {
            let a = analyze_d(a, domains, depth + 1);
            match op {
                UnOp::Neg => {
                    if a.nan {
                        return Iv::full();
                    }
                    Iv::new(a.hi.neg(), a.lo.neg(), false)
                }
                UnOp::Abs => {
                    if a.nan {
                        return Iv::full();
                    }
                    let hi = Bound::max(&a.lo.neg(), &a.hi);
                    let lo = match a.lo.as_fin() {
                        Some(f) if !f.is_zero() && !f.is_neg() => a.lo.clone(),
                        _ => Bound::fin(0),
                    };
                    Iv::new(lo, hi, false)
                }
                UnOp::Sqrt => {
                    if a.nan {
                        return Iv::full();
                    }
                    if let Some(hi) = a.hi.as_fin() {
                        if hi.is_neg() {
                            return Iv::full(); // always NaN
                        }
                    }
                    let lo = match a.lo.as_fin() {
                        Some(f) if !f.is_zero() && !f.is_neg() => {
                            Bound::Fin(sq_lo(f))
                        }
                        _ => Bound::fin(0),
                    };
                    let hi = match a.hi.as_fin() {
                        Some(f) => Bound::Fin(sq_hi(f)),
                        None => Bound::PosInf,
                    };
                    let nan = a.lo == Bound::NegInf
                        || a
                            .lo
                            .as_fin()
                            .map(|f| f.is_neg())
                            .unwrap_or(false);
                    Iv::new(lo, hi, nan)
                }
            }
        }
        Node::Bin(op, a, b) => {
            let a = analyze_d(a, domains, depth + 1);
            let b = analyze_d(b, domains, depth + 1);
            if a.nan || b.nan {
                return Iv::full();
            }
            match op {
                BinOp::Add => {
                    match (iadd(&a.lo, &b.lo), iadd(&a.hi, &b.hi)) {
                        (Some(lo), Some(hi)) => Iv::new(lo, hi, false),
                        _ => Iv::full(),
                    }
                }
                BinOp::Sub => {
                    match (
                        iadd(&a.lo, &b.hi.neg()),
                        iadd(&a.hi, &b.lo.neg()),
                    ) {
                        (Some(lo), Some(hi)) => Iv::new(lo, hi, false),
                        _ => Iv::full(),
                    }
                }
                BinOp::Mul => range2(imul, &a, &b),
                BinOp::Div => {
                    if bmay_zero(&b) {
                        return Iv::full();
                    }
                    range2(idiv, &a, &b)
                }
                BinOp::Min => Iv::new(
                    Bound::min(&a.lo, &b.lo),
                    Bound::min(&a.hi, &b.hi),
                    false,
                ),
                BinOp::Max => Iv::new(
                    Bound::max(&a.lo, &b.lo),
                    Bound::max(&a.hi, &b.hi),
                    false,
                ),
                BinOp::Copysign => {
                    let m = Bound::max(&a.lo.neg(), &a.hi); // |a| upper bound
                    if let Some(blo) = b.lo.as_fin() {
                        if !blo.is_zero() && !blo.is_neg() {
                            let lo = match a.lo.as_fin() {
                                Some(f) if !f.is_zero() && !f.is_neg() => {
                                    a.lo.clone()
                                }
                                _ => Bound::fin(0),
                            };
                            return Iv::new(lo, m, false);
                        }
                    }
                    if let Some(bhi) = b.hi.as_fin() {
                        if bhi.is_neg() {
                            // sign source is negative: value in [-m, hi]
                            // where hi = 0 unless |a| is provably negative
                            let lo = m.neg();
                            let hi = match a.hi.as_fin() {
                                Some(ahi) if ahi.is_neg() => a.hi.neg(),
                                _ => Bound::fin(0),
                            };
                            return Iv { lo, hi, nan: false };
                        }
                    }
                    Iv::new(m.neg(), m, false)
                }
            }
        }
        Node::Sel(_, t, e) => {
            let t = analyze_d(t, domains, depth + 1);
            let e = analyze_d(e, domains, depth + 1);
            t.join(&e)
        }
        // boolean-valued subterms (compares / and / or) never feed
        // arithmetic in our kernels; if they do, stay fully conservative.
        _ => Iv::full(),
    }
}

/// the 4-corner propagation for * and /
fn range2(
    f: fn(&Bound, &Bound) -> Option<Bound>,
    a: &Iv,
    b: &Iv,
) -> Iv {
    let mut pts: Vec<Bound> = Vec::with_capacity(4);
    for x in [&a.lo, &a.hi] {
        for y in [&b.lo, &b.hi] {
            match f(x, y) {
                Some(r) => pts.push(r),
                None => return Iv::full(),
            }
        }
    }
    let mut lo = pts[0].clone();
    let mut hi = pts[0].clone();
    for p in &pts[1..] {
        lo = Bound::min(&lo, p);
        hi = Bound::max(&hi, p);
    }
    Iv::new(lo, hi, false)
}
