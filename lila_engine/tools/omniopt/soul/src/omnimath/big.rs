//! OmniMath·big — the exact arithmetic plane (the Rust port of Python's
//! `fractions.Fraction` ground truth, zero crates.io dependencies).
//!
//! Python's exact evaluator does every + - * / in unbounded rationals and
//! rounds ONCE to binary32. To reproduce that ground truth in Rust without
//! a dependency, this module carries a minimal arbitrary-precision integer
//! (`BigInt`, sign + little-endian u32 limbs) and a normalized rational
//! (`Frac`, den > 0, gcd(num,den)=1). Everything the OmniMath pipeline
//! needs is here: add/sub/mul/div, total comparison, powers-of-two
//! scaling (cheap: shift a limb vector), round-half-even to an integer,
//! floor/ceil integer square roots, and checked conversion to u64/f64.
//!
//! Scale sanity: every exact op in the pipeline takes ALREADY-ROUNDED f32
//! values as operands (the exact path rounds after every op, exactly like
//! the Python one), so numerators stay under ~320 bits — far below what
//! the limb vector handles comfortably.

/// magnitude-little-endian, no high zero limbs; sign 0 ⇔ empty magnitude
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BigInt {
    pub(crate) neg: bool,
    pub(crate) mag: Vec<u32>,
}

impl BigInt {
    pub fn zero() -> Self {
        BigInt { neg: false, mag: vec![] }
    }

    pub fn from_i64(v: i64) -> Self {
        if v == 0 {
            return Self::zero();
        }
        let (neg, u) = if v < 0 { (true, v.unsigned_abs()) } else { (false, v as u64) };
        let mut b = BigInt::from_u64(u);
        b.neg = neg;
        b
    }

    pub fn from_u64(v: u64) -> Self {
        let mut mag = vec![v as u32];
        if v >> 32 != 0 {
            mag.push((v >> 32) as u32);
        }
        let mut b = BigInt { neg: false, mag };
        b.trim();
        b
    }

    pub fn is_zero(&self) -> bool {
        self.mag.is_empty()
    }

    pub fn is_neg(&self) -> bool {
        self.neg && !self.mag.is_empty()
    }

    pub fn is_odd(&self) -> bool {
        self.mag.first().map(|w| w & 1 == 1).unwrap_or(false)
    }

    /// number of significant bits (Python's int.bit_length()); 0 → 0
    pub fn bit_length(&self) -> usize {
        match self.mag.last() {
            None => 0,
            Some(&top) => (self.mag.len() - 1) * 32 + (32 - top.leading_zeros() as usize),
        }
    }

    fn trim(&mut self) {
        while self.mag.last() == Some(&0) {
            self.mag.pop();
        }
        if self.mag.is_empty() {
            self.neg = false;
        }
    }

    pub fn from_u32_slice(words: &[u32]) -> Self {
        let mut b = BigInt { neg: false, mag: words.to_vec() };
        b.trim();
        b
    }

    /// 2^k (k >= 0)
    pub fn pow2(k: usize) -> Self {
        let mut mag = vec![0u32; k / 32];
        mag.push(1u32 << (k % 32));
        BigInt { neg: false, mag }
    }

    /// value * 2^k (k may be negative)
    pub fn shl(&self, k: i64) -> BigInt {
        if self.is_zero() || k == 0 {
            return self.clone();
        }
        if k < 0 {
            return self.shr_bits((-k) as usize);
        }
        let k = k as usize;
        let (words, bits) = (k / 32, k % 32);
        let mut mag = vec![0u32; words];
        if bits == 0 {
            mag.extend_from_slice(&self.mag);
        } else {
            let mut carry = 0u32;
            for &w in &self.mag {
                mag.push((w << bits) | carry);
                carry = w >> (32 - bits);
            }
            if carry != 0 {
                mag.push(carry);
            }
        }
        let mut out = BigInt { neg: self.neg, mag };
        out.trim();
        out
    }

    /// value >> n (arithmetic on the magnitude; sign preserved; truncates)
    pub fn shr_bits(&self, n: usize) -> BigInt {
        let (words, bits) = (n / 32, n % 32);
        if words >= self.mag.len() {
            return Self::zero();
        }
        let src = &self.mag[words..];
        let mut mag = Vec::with_capacity(src.len());
        if bits == 0 {
            mag.extend_from_slice(src);
        } else {
            for i in 0..src.len() {
                let lo = src[i] >> bits;
                let hi = if i + 1 < src.len() { src[i + 1] << (32 - bits) } else { 0 };
                mag.push(lo | hi);
            }
        }
        let mut out = BigInt { neg: self.neg, mag };
        out.trim();
        out
    }

    pub fn cmp_mag(a: &[u32], b: &[u32]) -> std::cmp::Ordering {
        use std::cmp::Ordering::*;
        if a.len() != b.len() {
            return a.len().cmp(&b.len());
        }
        for i in (0..a.len()).rev() {
            if a[i] != b[i] {
                return a[i].cmp(&b[i]);
            }
        }
        Equal
    }

    pub fn cmp(&self, other: &BigInt) -> std::cmp::Ordering {
        use std::cmp::Ordering::*;
        match (self.is_neg(), other.is_neg()) {
            (false, true) => Greater,
            (true, false) => Less,
            (false, false) => Self::cmp_mag(&self.mag, &other.mag),
            (true, true) => Self::cmp_mag(&other.mag, &self.mag),
        }
    }

    pub fn cmp_i64(&self, v: i64) -> std::cmp::Ordering {
        self.cmp(&BigInt::from_i64(v))
    }

    fn add_mag(a: &[u32], b: &[u32]) -> Vec<u32> {
        let (long, short) = if a.len() >= b.len() { (a, b) } else { (b, a) };
        let mut out = Vec::with_capacity(long.len() + 1);
        let mut carry = 0u64;
        for i in 0..long.len() {
            let s = long[i] as u64 + *short.get(i).unwrap_or(&0) as u64 + carry;
            out.push(s as u32);
            carry = s >> 32;
        }
        if carry != 0 {
            out.push(carry as u32);
        }
        out
    }

    /// |a| - |b|, requires |a| >= |b|
    fn sub_mag(a: &[u32], b: &[u32]) -> Vec<u32> {
        let mut out = Vec::with_capacity(a.len());
        let mut borrow = 0i64;
        for i in 0..a.len() {
            let d = a[i] as i64 - *b.get(i).unwrap_or(&0) as i64 - borrow;
            if d < 0 {
                out.push((d + (1i64 << 32)) as u32);
                borrow = 1;
            } else {
                out.push(d as u32);
                borrow = 0;
            }
        }
        while out.last() == Some(&0) {
            out.pop();
        }
        out
    }

    pub fn add(&self, other: &BigInt) -> BigInt {
        if self.is_zero() {
            return other.clone();
        }
        if other.is_zero() {
            return self.clone();
        }
        if self.neg == other.neg {
            let mut out = BigInt { neg: self.neg, mag: Self::add_mag(&self.mag, &other.mag) };
            out.trim();
            return out;
        }
        match Self::cmp_mag(&self.mag, &other.mag) {
            std::cmp::Ordering::Equal => Self::zero(),
            std::cmp::Ordering::Greater => {
                let mut out =
                    BigInt { neg: self.neg, mag: Self::sub_mag(&self.mag, &other.mag) };
                out.trim();
                out
            }
            std::cmp::Ordering::Less => {
                let mut out =
                    BigInt { neg: other.neg, mag: Self::sub_mag(&other.mag, &self.mag) };
                out.trim();
                out
            }
        }
    }

    pub fn neg(&self) -> BigInt {
        let mut out = self.clone();
        if !out.is_zero() {
            out.neg = !out.neg;
        }
        out
    }

    pub fn sub(&self, other: &BigInt) -> BigInt {
        self.add(&other.neg())
    }

    pub fn mul(&self, other: &BigInt) -> BigInt {
        if self.is_zero() || other.is_zero() {
            return Self::zero();
        }
        let mut out = vec![0u32; self.mag.len() + other.mag.len()];
        for (i, &a) in self.mag.iter().enumerate() {
            if a == 0 {
                continue;
            }
            let mut carry = 0u64;
            for (j, &b) in other.mag.iter().enumerate() {
                let cur = out[i + j] as u64 + a as u64 * b as u64 + carry;
                out[i + j] = cur as u32;
                carry = cur >> 32;
            }
            let mut k = i + other.mag.len();
            while carry != 0 {
                let cur = out[k] as u64 + carry;
                out[k] = cur as u32;
                carry = cur >> 32;
                k += 1;
            }
        }
        let mut out = BigInt { neg: self.neg != other.neg, mag: out };
        out.trim();
        out
    }

    /// (quotient, remainder) with remainder's sign following the dividend
    /// (Python's divmod on positives here — callers pass magnitudes via
    /// Frac which keeps den > 0 and handles signs separately).
    pub fn divmod(&self, other: &BigInt) -> (BigInt, BigInt) {
        assert!(!other.is_zero(), "division by zero");
        if self.is_zero() {
            return (Self::zero(), Self::zero());
        }
        // dividend smaller than the divisor: q = 0, r = self
        if Self::cmp_mag(&self.mag, &other.mag) == std::cmp::Ordering::Less {
            let mut rb = BigInt { neg: self.neg, mag: self.mag.clone() };
            rb.trim();
            return (Self::zero(), rb);
        }
        // fast path: divisor is a single limb
        if other.mag.len() == 1 {
            let d = other.mag[0] as u64;
            let mut q = vec![0u32; self.mag.len()];
            let mut rem = 0u64;
            for i in (0..self.mag.len()).rev() {
                let cur = (rem << 32) | self.mag[i] as u64;
                q[i] = (cur / d) as u32;
                rem = cur % d;
            }
            let mut qb = BigInt { neg: self.neg != other.neg, mag: q };
            qb.trim();
            let mut rb = BigInt { neg: self.neg, mag: vec![rem as u32] };
            rb.trim();
            return (qb, rb);
        }
        // Knuth algorithm D (base 2^32)
        let n = other.mag.len();
        let m = self.mag.len() - n;
        // normalize: shift so the divisor's top limb has its high bit set
        let s = other.mag[n - 1].leading_zeros();
        let v = Self::shl_mag(&other.mag, s);
        let mut u = Self::shl_mag(&self.mag, s);
        u.push(0); // one extra limb
        let mut q = vec![0u32; m + 1];
        let vtop = v[n - 1] as u64;
        let vsec = if n >= 2 { v[n - 2] as u64 } else { 0 };
        for j in (0..=m).rev() {
            let num = ((u[j + n] as u64) << 32) | u[j + n - 1] as u64;
            let mut qhat = num / vtop;
            let mut rhat = num % vtop;
            while qhat >= 1u64 << 32
                || qhat * vsec > ((rhat << 32) | u[j + n - 2].max(0) as u64)
            {
                // second condition guarded: j+n-2 >= 0 since n >= 2 here
                qhat -= 1;
                rhat += vtop;
                if rhat >= 1u64 << 32 {
                    break;
                }
            }
            // multiply-subtract: u[j..j+n+1] -= qhat * v
            let mut borrow = 0i64;
            let mut carry = 0u64;
            for i in 0..n {
                let p = qhat * v[i] as u64 + carry;
                carry = p >> 32;
                let d = u[j + i] as i64 - (p as u32) as i64 - borrow;
                if d < 0 {
                    u[j + i] = (d + (1i64 << 32)) as u32;
                    borrow = 1;
                } else {
                    u[j + i] = d as u32;
                    borrow = 0;
                }
            }
            let d = u[j + n] as i64 - carry as i64 - borrow;
            if d < 0 {
                // qhat was one too big: add back
                u[j + n] = (d + (1i64 << 32)) as u32;
                qhat -= 1;
                let mut c = 0u64;
                for i in 0..n {
                    let s = u[j + i] as u64 + v[i] as u64 + c;
                    u[j + i] = s as u32;
                    c = s >> 32;
                }
                u[j + n] = (u[j + n] as u64 + c) as u32;
            } else {
                u[j + n] = d as u32;
            }
            q[j] = qhat as u32;
        }
        let mut qb = BigInt { neg: self.neg != other.neg, mag: q };
        qb.trim();
        let rem = Self::shr_mag(&u[..n], s);
        let mut rb = BigInt { neg: self.neg, mag: rem };
        rb.trim();
        (qb, rb)
    }

    fn shl_mag(mag: &[u32], s: u32) -> Vec<u32> {
        if s == 0 {
            return mag.to_vec();
        }
        let mut out = Vec::with_capacity(mag.len() + 1);
        let mut carry = 0u32;
        for &w in mag {
            out.push((w << s) | carry);
            carry = w >> (32 - s);
        }
        if carry != 0 {
            out.push(carry);
        }
        out
    }

    fn shr_mag(mag: &[u32], s: u32) -> Vec<u32> {
        if s == 0 {
            return mag.to_vec();
        }
        let mut out = Vec::with_capacity(mag.len());
        for i in 0..mag.len() {
            let lo = mag[i] >> s;
            let hi = if i + 1 < mag.len() { mag[i + 1] << (32 - s) } else { 0 };
            out.push(lo | hi);
        }
        while out.last() == Some(&0) {
            out.pop();
        }
        out
    }

    /// truncated division by a small u64 (remainder ignored) — used by isqrt
    pub fn div_small(&self, d: u64) -> BigInt {
        let (q, _) = self.divmod(&BigInt::from_u64(d));
        q
    }

    /// integer square root of a non-negative value (Newton, exact floor)
    pub fn isqrt(&self) -> BigInt {
        assert!(!self.is_neg(), "isqrt of negative");
        if self.is_zero() {
            return Self::zero();
        }
        let bits = self.bit_length();
        // initial guess: 2^ceil(bits/2)
        let mut r = BigInt::pow2((bits + 1) / 2);
        loop {
            // r = (r + self/r) / 2
            let (qt, _) = self.divmod(&r);
            let next = r.add(&qt).shr_bits(1);
            if next.cmp(&r) == std::cmp::Ordering::Greater || next == r {
                // converged (Newton oscillates between floor and floor+1)
                let mut cand = r;
                // take the smaller of the oscillation pair
                if next.cmp(&cand) == std::cmp::Ordering::Less {
                    cand = next;
                }
                // floor-fix: while (cand+1)^2 <= self: cand += 1 (at most once)
                let c1 = cand.add(&BigInt::from_i64(1));
                let sq = c1.mul(&c1);
                if sq.cmp(self) != std::cmp::Ordering::Greater {
                    cand = c1;
                }
                let sq0 = cand.mul(&cand);
                assert!(sq0.cmp(self) != std::cmp::Ordering::Greater, "isqrt bug");
                return cand;
            }
            r = next;
        }
    }

    /// Euclid-free binary gcd of magnitudes
    pub fn gcd(a: &BigInt, b: &BigInt) -> BigInt {
        let mut x = a.clone();
        let mut y = b.clone();
        x.neg = false;
        y.neg = false;
        if x.is_zero() {
            return y;
        }
        if y.is_zero() {
            return x;
        }
        // strip common factors of two
        let mut shift = 0usize;
        while !x.is_odd() && !y.is_odd() {
            x = x.shr_bits(1);
            y = y.shr_bits(1);
            shift += 1;
        }
        while !x.is_odd() {
            x = x.shr_bits(1);
        }
        loop {
            while !y.is_odd() {
                y = y.shr_bits(1);
            }
            match x.cmp(&y) {
                std::cmp::Ordering::Greater => std::mem::swap(&mut x, &mut y),
                std::cmp::Ordering::Equal => break,
                std::cmp::Ordering::Less => {}
            }
            y = y.sub(&x);
            if y.is_zero() {
                break;
            }
        }
        x.shl(shift as i64)
    }

    /// exact decimal string → BigInt (the parser's literal path)
    pub fn parse_decimal(s: &str) -> Option<BigInt> {
        let mut out = Self::zero();
        let ten = BigInt::from_i64(10);
        for c in s.chars() {
            let d = c.to_digit(10)?;
            out = out.mul(&ten).add(&BigInt::from_i64(d as i64));
        }
        Some(out)
    }

    pub fn to_u64(&self) -> Option<u64> {
        if self.is_neg() || self.mag.len() > 2 {
            return None;
        }
        let mut v = *self.mag.first().unwrap_or(&0) as u64;
        if self.mag.len() == 2 {
            v |= (self.mag[1] as u64) << 32;
        }
        Some(v)
    }

    pub fn to_i64(&self) -> Option<i64> {
        let u = self.to_u64()?;
        if self.neg {
            if u > (i64::MAX as u64) + 1 {
                None
            } else {
                Some(-(u as i64))
            }
        } else if u <= i64::MAX as u64 {
            Some(u as i64)
        } else {
            None
        }
    }
}

/// exact rational, den > 0, gcd(|num|, den) = 1 (Python `Fraction`'s job)
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Frac {
    pub n: BigInt,
    pub d: BigInt,
}

impl Frac {
    pub fn zero() -> Self {
        Frac { n: BigInt::zero(), d: BigInt::from_i64(1) }
    }

    pub fn from_int(v: i64) -> Self {
        Frac { n: BigInt::from_i64(v), d: BigInt::from_i64(1) }
    }

    /// alias kept for call-site symmetry with BigInt::from_i64
    pub fn from_i64(v: i64) -> Self {
        Frac { n: BigInt::from_i64(v), d: BigInt::from_i64(1) }
    }

    /// num / den (den > 0); normalizes by gcd
    pub fn new(n: BigInt, d: BigInt) -> Self {
        assert!(!d.is_zero() && !d.is_neg(), "Frac den must be positive");
        if n.is_zero() {
            return Frac::zero();
        }
        let g = BigInt::gcd(&n, &d);
        let n = n.divmod(&g).0;
        let d = d.divmod(&g).0;
        let mut out = Frac { n, d };
        out.fix_sign();
        out
    }

    fn fix_sign(&mut self) {
        if self.n.is_neg() {
            // den already positive
        }
        if self.d.is_neg() {
            self.d = self.d.neg();
            self.n = self.n.neg();
        }
    }

    pub fn is_zero(&self) -> bool {
        self.n.is_zero()
    }

    pub fn is_neg(&self) -> bool {
        self.n.is_neg()
    }

    pub fn neg(&self) -> Frac {
        Frac { n: self.n.neg(), d: self.d.clone() }
    }

    pub fn add(&self, other: &Frac) -> Frac {
        // den = d1*d2/g1/g2 keeps the gcd work small
        let g1 = BigInt::gcd(&self.d, &other.d);
        if g1.bit_length() == 0 {
            // coprime dens
            let n = self.n.mul(&other.d).add(&other.n.mul(&self.d));
            let d = self.d.mul(&other.d);
            return Frac::new(n, d);
        }
        let d1o = self.d.divmod(&g1).0;
        let d2o = other.d.divmod(&g1).0;
        let n = self.n.mul(&d2o).add(&other.n.mul(&d1o));
        let d = d1o.mul(&other.d);
        Frac::new(n, d)
    }

    pub fn sub(&self, other: &Frac) -> Frac {
        self.add(&other.neg())
    }

    pub fn mul(&self, other: &Frac) -> Frac {
        // cross-cancel first (keeps the gcd cheap)
        let g1 = BigInt::gcd(&self.n, &other.d);
        let g2 = BigInt::gcd(&other.n, &self.d);
        let n1 = if g1.bit_length() == 0 { self.n.clone() } else { self.n.divmod(&g1).0 };
        let d2 = if g1.bit_length() == 0 { other.d.clone() } else { other.d.divmod(&g1).0 };
        let n2 = if g2.bit_length() == 0 { other.n.clone() } else { other.n.divmod(&g2).0 };
        let d1 = if g2.bit_length() == 0 { self.d.clone() } else { self.d.divmod(&g2).0 };
        let mut out = Frac { n: n1.mul(&n2), d: d1.mul(&d2) };
        out.fix_sign();
        if out.n.is_zero() {
            return Frac::zero();
        }
        out
    }

    pub fn div(&self, other: &Frac) -> Frac {
        assert!(!other.is_zero(), "division by zero rational");
        let mut flipped = Frac { n: other.d.clone(), d: other.n.clone() };
        flipped.fix_sign();
        self.mul(&flipped)
    }

    pub fn cmp(&self, other: &Frac) -> std::cmp::Ordering {
        // cross multiply (dens positive)
        let l = self.n.mul(&other.d);
        let r = other.n.mul(&self.d);
        l.cmp(&r)
    }

    pub fn cmp_int(&self, v: i64) -> std::cmp::Ordering {
        self.cmp(&Frac::from_int(v))
    }

    /// floor(log2(self)) — exact when self is a power of two, else the floor
    pub fn floor_log2(&self) -> i64 {
        assert!(!self.is_zero());
        let bl = self.n.bit_length() as i64 - self.d.bit_length() as i64;
        // candidate: 2^bl <= self < 2^(bl+2); tighten
        let two = Frac { n: BigInt::from_i64(2), d: BigInt::from_i64(1) };
        let mut e = bl;
        let at = |k: i64| {
            // self vs 2^k
            if k >= 0 {
                let p = BigInt::pow2(k as usize);
                self.n.cmp(&self.d.mul(&p))
            } else {
                let p = BigInt::pow2((-k) as usize);
                self.n.mul(&p).cmp(&self.d)
            }
        };
        if at(e + 1) != std::cmp::Ordering::Less {
            e += 1;
        }
        while e > -1_000_000 && at(e) == std::cmp::Ordering::Less {
            e -= 1;
        }
        let _ = &two;
        e
    }

    /// self * 2^k (exact, cheap)
    pub fn mul_pow2(&self, k: i64) -> Frac {
        if k == 0 || self.is_zero() {
            return self.clone();
        }
        if k > 0 {
            Frac { n: self.n.shl(k), d: self.d.clone() }
        } else {
            Frac { n: self.n.clone(), d: self.d.shl(-k) }
        }
    }

    /// round(self * 2^k) to an integer, ties to even — Python's
    /// `_round_half_even(scaled)` where scaled = fr·2^k
    pub fn round_scaled(&self, k: i64) -> BigInt {
        // numerator/denominator of self·2^k
        let (num, den) = if k >= 0 {
            (self.n.shl(k), self.d.clone())
        } else {
            (self.n.clone(), self.d.shl(-k))
        };
        let neg = num.is_neg();
        let (q, r) = num.divmod(&den);
        if r.is_zero() {
            return q;
        }
        // compare 2r vs den
        let r2 = r.shl(1);
        let mut out = q;
        match r2.cmp(&den) {
            std::cmp::Ordering::Greater => out = out.add(&BigInt::from_i64(if neg { -1 } else { 1 })),
            std::cmp::Ordering::Equal => {
                if out.is_odd() {
                    out = out.add(&BigInt::from_i64(if neg { -1 } else { 1 }));
                }
            }
            std::cmp::Ordering::Less => {}
        }
        out
    }

    /// floor(self) as i64 when the value is a small integer, else None
    pub fn to_i64_exact(&self) -> Option<i64> {
        if self.d.bit_length() == 1 {
            // den == 1
            self.n.to_i64()
        } else {
            None
        }
    }
}
