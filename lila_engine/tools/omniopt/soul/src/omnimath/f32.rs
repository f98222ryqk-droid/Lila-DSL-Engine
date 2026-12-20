//! OmniMath·f32 — exact IEEE-754 binary32 semantics (the Rust port of
//! `f32.py`).
//!
//! Two evaluators live here and the test suite cross-checks them:
//!
//!  * fast path : f64 arithmetic + one f64→f32 round after every op.
//!    Sound by the double-rounding theorem (Figueroa 1995): f64 (p=53)
//!    >= 2·24+2 bits, so wide-computed + - * / sqrt rounded once to the
//!    narrow format is bit-identical to the correctly-rounded narrow
//!    result, subnormal outcomes included.  (Rust's `f64 as f32` cast is
//!    a correctly-rounded conversion incl. overflow→∞ — the same
//!    semantics CPython's `struct.pack('<f', …)` gives.)
//!  * exact path: [`crate::omnimath::big::Frac`] rationals, rounded ONCE
//!    to f32 by [`round_f32`]; sqrt decided by exact integer midpoint
//!    comparison.  No theorem is trusted on this path.
//!
//! Value domain: f64s that are exactly representable binary32 values
//! (inf / -inf / NaN allowed).  All ops return such values.

use super::big::{BigInt, Frac};

pub const INF: f64 = f64::INFINITY;
pub const NINF: f64 = f64::NEG_INFINITY;
pub const NAN: f64 = f64::NAN;
pub const PZERO: f64 = 0.0;
pub const NZERO: f64 = -0.0;
pub const F32_MAX: f64 = f32::MAX as f64;

/// True iff x is inf/nan or survives a f64→f32→f64 round trip exactly.
pub fn is_f32_value(x: f64) -> bool {
    if x.is_nan() || x.is_infinite() {
        return true;
    }
    (x as f32) as f64 == x
}

/// Round a f64 to the nearest f32 value (half-even; overflow → ∞).
pub fn f32_round(x: f64) -> f64 {
    if x.is_nan() || x.is_infinite() || x == 0.0 {
        return x;
    }
    (x as f32) as f64
}

// ---------------------------------------------------------------------------
// fast path: f64 arithmetic + one rounding  (Figueroa-sound for f32)

pub fn add(a: f64, b: f64) -> f64 {
    if a.is_nan() || b.is_nan() {
        return NAN;
    }
    let r = a + b;
    if r.is_nan() {
        return NAN; // inf + -inf
    }
    if a.is_infinite() || b.is_infinite() {
        return r;
    }
    f32_round(r)
}

pub fn sub(a: f64, b: f64) -> f64 {
    if a.is_nan() || b.is_nan() {
        return NAN;
    }
    let r = a - b;
    if r.is_nan() {
        return NAN;
    }
    if a.is_infinite() || b.is_infinite() {
        return r;
    }
    f32_round(r)
}

pub fn mul(a: f64, b: f64) -> f64 {
    if a.is_nan() || b.is_nan() {
        return NAN;
    }
    let r = a * b;
    if r.is_nan() {
        return NAN; // 0 * inf
    }
    if a.is_infinite() || b.is_infinite() {
        return r;
    }
    f32_round(r)
}

/// IEEE division semantics (never raises).
pub fn div(a: f64, b: f64) -> f64 {
    if a.is_nan() || b.is_nan() {
        return NAN;
    }
    let neg = sgn(a) != sgn(b);
    if b == 0.0 {
        if a == 0.0 || a.is_infinite() {
            return NAN;
        }
        return if neg { NINF } else { INF };
    }
    if a.is_infinite() {
        if b.is_infinite() {
            return NAN;
        }
        return if neg { NINF } else { INF };
    }
    if b.is_infinite() {
        return if neg { NZERO } else { PZERO };
    }
    f32_round(a / b)
}

pub fn sqrt(a: f64) -> f64 {
    if a.is_nan() || a < 0.0 {
        return NAN;
    }
    if a == 0.0 {
        return a; // sqrt(+0)=+0, sqrt(-0)=-0
    }
    if a.is_infinite() {
        return INF;
    }
    f32_round(a.sqrt())
}

/// Single-rounding a*b+c (tier B only — not in the strict contract).
pub fn fma(a: f64, b: f64, c: f64) -> f64 {
    if a.is_nan() || b.is_nan() || c.is_nan() {
        return NAN;
    }
    f32_round(a * b + c)
}

pub fn copysign(a: f64, b: f64) -> f64 {
    if a.is_nan() {
        return a;
    }
    f64::copysign(a, b)
}

pub fn amin(a: f64, b: f64) -> f64 {
    xmin(a, b)
}

pub fn amax(a: f64, b: f64) -> f64 {
    xmax(a, b)
}

/// True iff x carries the negative sign bit (incl -0, -inf, -nan).
fn sgn(x: f64) -> bool {
    x.is_sign_negative()
}

// ---------------------------------------------------------------------------
// exact (rational reference) ops

/// the exact rational value of an f32-valued f64 (bit decode, exact)
pub fn frac_of(v: f64) -> Frac {
    let bits = (v as f32).to_bits();
    let sign = (bits >> 31) & 1 == 1;
    let exp = ((bits >> 23) & 0xFF) as i64;
    let mant = (bits & 0x7FFFFF) as u64;
    let fr = if exp == 0 {
        // zero or subnormal: ±mant · 2^-149
        if mant == 0 {
            return Frac::zero();
        }
        Frac::new(BigInt::from_u64(mant), BigInt::pow2(149))
    } else {
        // value = (mant | 2^23) · 2^(exp-150)
        let m = BigInt::from_u64(mant + (1 << 23));
        let shift = 150 - exp;
        if shift > 0 {
            Frac::new(m, BigInt::pow2(shift as usize))
        } else if shift < 0 {
            Frac { n: m.shl(-shift), d: BigInt::from_i64(1) }
        } else {
            Frac::new(m, BigInt::from_i64(1))
        }
    };
    if sign {
        fr.neg()
    } else {
        fr
    }
}

/// the EXACT rational value of an arbitrary f64 (52-bit mantissa decode) —
/// used where Python wrote `Fraction(x)` on plain doubles (raw domain
/// bounds in the test suite)
pub fn frac_of_f64(v: f64) -> Frac {
    if v == 0.0 {
        return Frac::zero();
    }
    let bits = v.to_bits();
    let sign = (bits >> 63) & 1 == 1;
    let biased = ((bits >> 52) & 0x7FF) as i64;
    let mant = bits & ((1u64 << 52) - 1);
    let fr = if biased == 0 {
        // subnormal f64 (never occurs in our domains, stay exact)
        Frac::new(BigInt::from_u64(mant), BigInt::pow2(1074))
    } else {
        let e = biased - 1023; // value = (mant | 2^52) · 2^(e-52)
        if e >= 52 {
            Frac { n: BigInt::from_u64(mant | (1 << 52)).shl((e - 52) as i64), d: BigInt::from_i64(1) }
        } else {
            Frac::new(BigInt::from_u64(mant | (1 << 52)), BigInt::pow2((52 - e) as usize))
        }
    };
    if sign {
        fr.neg()
    } else {
        fr
    }
}

fn rnd(fr: Frac) -> f64 {
    round_f32(&fr)
}

pub fn xneg(a: f64) -> f64 {
    if a.is_nan() {
        return a;
    }
    -a
}

pub fn xadd(a: f64, b: f64) -> f64 {
    if a.is_nan() || b.is_nan() {
        return NAN;
    }
    if a.is_infinite() || b.is_infinite() {
        if a.is_infinite() && b.is_infinite() && (a > 0.0) != (b > 0.0) {
            return NAN;
        }
        return if a.is_infinite() { a } else { b };
    }
    let s = frac_of(a).add(&frac_of(b));
    if s.is_zero() {
        if a == 0.0 && b == 0.0 {
            return if sgn(a) && sgn(b) { NZERO } else { PZERO };
        }
        return PZERO; // exact cancellation → +0 in round-nearest
    }
    rnd(s)
}

pub fn xsub(a: f64, b: f64) -> f64 {
    if a.is_nan() || b.is_nan() {
        return NAN;
    }
    xadd(a, xneg(b))
}

pub fn xmul(a: f64, b: f64) -> f64 {
    if a.is_nan() || b.is_nan() {
        return NAN;
    }
    let zs = sgn(a) != sgn(b); // product sign for zero results
    if a.is_infinite() || b.is_infinite() {
        if a == 0.0 || b == 0.0 {
            return NAN;
        }
        return if zs { NINF } else { INF };
    }
    let s = frac_of(a).mul(&frac_of(b));
    if s.is_zero() {
        return if zs { NZERO } else { PZERO };
    }
    rnd(s)
}

pub fn xdiv(a: f64, b: f64) -> f64 {
    if a.is_nan() || b.is_nan() {
        return NAN;
    }
    let zs = sgn(a) != sgn(b);
    if b == 0.0 {
        if a == 0.0 || a.is_infinite() {
            return NAN;
        }
        return if zs { NINF } else { INF };
    }
    if a.is_infinite() {
        if b.is_infinite() {
            return NAN;
        }
        return if zs { NINF } else { INF };
    }
    if b.is_infinite() {
        return if zs { NZERO } else { PZERO };
    }
    let s = frac_of(a).div(&frac_of(b));
    if s.is_zero() {
        return if zs { NZERO } else { PZERO };
    }
    rnd(s)
}

/// Correctly-rounded f32 sqrt by exact integer midpoint comparison.
pub fn xsqrt(a: f64) -> f64 {
    if a.is_nan() {
        return NAN;
    }
    if a < 0.0 {
        return NAN;
    }
    if a == 0.0 {
        return a; // sqrt(+0)=+0, sqrt(-0)=-0
    }
    if a.is_infinite() {
        return INF;
    }
    let fr = frac_of(a);
    // e2 = floor(log2(sqrt(fr)))  =>  sqrt(fr) in [2^e2, 2^(e2+1))
    let cmp_pow2 = |fr: &Frac, k: i64| -> std::cmp::Ordering {
        if k >= 0 {
            let p = BigInt::pow2(k as usize);
            fr.n.cmp(&fr.d.mul(&p))
        } else {
            let p = BigInt::pow2((-k) as usize);
            fr.n.mul(&p).cmp(&fr.d)
        }
    };
    let mut e = fr.n.bit_length() as i64 - fr.d.bit_length() as i64;
    if cmp_pow2(&fr, e) == std::cmp::Ordering::Less {
        e -= 1;
    }
    if cmp_pow2(&fr, e + 1) != std::cmp::Ordering::Less {
        e += 1;
    }
    // floor(e / 2) with Python floor semantics
    let mut e2 = (e - e.rem_euclid(2)) / 2;
    if cmp_pow2(&fr, 2 * e2) == std::cmp::Ordering::Less {
        e2 -= 1;
    }
    if cmp_pow2(&fr, 2 * e2 + 2) != std::cmp::Ordering::Less {
        e2 += 1;
    }
    // candidate mantissa: v = sqrt(fr)·2^(23-e2) in [2^23, 2^24)
    // v² = fr·2^(46-2·e2)   (Python: pow46 = two ** (46 - 2*e2))
    let v2 = fr.mul_pow2(46 - 2 * e2);
    let num = v2.n;
    let den = v2.d;
    // seed s = floor(v·4^K) to bracket the candidate mantissa
    let k: i64 = 40;
    let scaled = num.shl(2 * k).divmod(&den).0;
    let s = scaled.isqrt();
    let s_hi = s.shr_bits(k as usize).to_u64().unwrap_or(u64::MAX) as i64;
    let lo = std::cmp::max(s_hi - 2, 1i64 << 23);
    let hi = s_hi + 2;
    // q_strict = smallest integer with v < q_strict
    let mut q_strict = hi + 1;
    for cand in lo..=hi + 1 {
        let lhs = num.clone();
        let rhs = BigInt::from_i64(cand)
            .mul(&BigInt::from_i64(cand))
            .mul(&den);
        if lhs.cmp(&rhs) == std::cmp::Ordering::Less {
            q_strict = cand;
            break;
        }
    }
    let below = q_strict - 1; // v in [below, below+1)
    // is v exactly below+1/2 ?  <=>  4·num == (2·below+1)²·den
    let mid = BigInt::from_i64(2 * below + 1).mul(&BigInt::from_i64(2 * below + 1)).mul(&den);
    let four_num = num.shl(2);
    let q = if four_num == mid {
        if below % 2 == 0 {
            below
        } else {
            below + 1
        } // ties to even
    } else if four_num.cmp(&mid) == std::cmp::Ordering::Greater {
        below + 1
    } else {
        below
    };
    let mut q = q;
    let mut e2 = e2;
    if q == 1 << 24 {
        e2 += 1;
        q = 1 << 23;
    }
    // val = q·2^(e2-23), exactly representable
    (q as f64) * 2f64.powi((e2 - 23) as i32)
}

pub fn xabs(a: f64) -> f64 {
    a.abs()
}

pub fn xcopysign(a: f64, b: f64) -> f64 {
    if a.is_nan() {
        return a; // canonical NaN keeps its sign; sign source irrelevant
    }
    f64::copysign(a, b)
}

/// IEEE minNum-style: NaN operand is skipped; ties return the first.
pub fn xmin(a: f64, b: f64) -> f64 {
    if a.is_nan() {
        return b;
    }
    if b.is_nan() {
        return a;
    }
    if b < a {
        return b;
    }
    a
}

pub fn xmax(a: f64, b: f64) -> f64 {
    if a.is_nan() {
        return b;
    }
    if b.is_nan() {
        return a;
    }
    if b > a {
        return b;
    }
    a
}

// ---------------------------------------------------------------------------
// exact rounding: Frac -> f32 (round-to-nearest, ties-to-even)

/// Correctly-rounded f32 of an exact rational (round-half-even).
pub fn round_f32(fr: &Frac) -> f64 {
    if fr.is_zero() {
        return PZERO;
    }
    let neg = fr.is_neg();
    let out = round_f32_abs(&if neg { fr.neg() } else { fr.clone() });
    if neg {
        -out
    } else {
        out
    }
}

fn round_f32_abs(fr: &Frac) -> f64 {
    let cmp_pow2 = |fr: &Frac, k: i64| -> std::cmp::Ordering {
        if k >= 0 {
            let p = BigInt::pow2(k as usize);
            fr.n.cmp(&fr.d.mul(&p))
        } else {
            let p = BigInt::pow2((-k) as usize);
            fr.n.mul(&p).cmp(&fr.d)
        }
    };
    // e = floor(log2(fr))
    let mut e = fr.n.bit_length() as i64 - fr.d.bit_length() as i64;
    if cmp_pow2(fr, e + 1) != std::cmp::Ordering::Less {
        e += 1;
    }
    while e > -2000 && cmp_pow2(fr, e) == std::cmp::Ordering::Less {
        e -= 1;
    }

    if e < -126 {
        // subnormal: scaled = fr·2^149, round half-even
        let scaled = fr.mul_pow2(149);
        let q = scaled.round_scaled(0);
        if q.cmp_i64(1 << 23) != std::cmp::Ordering::Less {
            // rounded up into the normal range (cannot happen for
            // fr < 2^-126 by construction, but stay exact)
            return (q.to_u64().expect("q fits") as f64) * 2f64.powi(-149);
        }
        return (q.to_u64().expect("q fits") as f64) * 2f64.powi(-149);
    }

    // normal: q = round(fr·2^(23-e)) in [2^23, 2^24]
    let scaled = fr.mul_pow2(23 - e);
    let mut q = scaled.round_scaled(0);
    if q.cmp_i64(1 << 24) == std::cmp::Ordering::Equal {
        e += 1;
        q = BigInt::from_i64(1 << 23);
    }
    if e > 127 {
        return INF;
    }
    // value = q·2^(e-23); exactly representable in f64 (24-bit mantissa)
    (q.to_u64().expect("q fits") as f64) * 2f64.powi((e - 23) as i32)
}

// ---------------------------------------------------------------------------
// output equality / ulp distance

/// the f32 bit pattern of an f32-valued f64 (NaNs canonicalized by caller)
pub fn bits(x: f64) -> u32 {
    (x as f32).to_bits()
}

/// Output-equality: identical bits, with all-NaN treated as one value.
pub fn same_bits(a: f64, b: f64) -> bool {
    if a.is_nan() && b.is_nan() {
        return true;
    }
    if a.is_nan() || b.is_nan() {
        return false;
    }
    (a as f32).to_bits() == (b as f32).to_bits()
}

/// ULP distance between two f32 values (for the approximate tier).
pub fn ulp_diff(a: f64, b: f64) -> u64 {
    if a.is_nan() && b.is_nan() {
        return 0;
    }
    if a.is_nan() || b.is_nan() {
        return 1 << 30;
    }
    let ia = (a as f32).to_bits();
    let ib = (b as f32).to_bits();
    let ordered = |i: u32| -> u32 {
        // IEEE-754 total-order trick: sign-magnitude → monotonic integer
        if i & 0x8000_0000 != 0 {
            !i
        } else {
            i | 0x8000_0000
        }
    };
    (ordered(ia) as i64 - ordered(ib) as i64).unsigned_abs() as u64
}
