//! OmniMath·rng — MT19937 with CPython's `random.Random(seed)` stream
//! parity.
//!
//! The Python verifier consumes `random.Random(seed)` streams (uniform,
//! randrange, choice, getrandbits).  This module reproduces that stream
//! EXACTLY — same seeding (init_by_array on the absolute seed's 32-bit
//! words), same genrand_int32, same genrand_res53 for random(), same
//! _randbelow-with-getrandbits consumption pattern — so the Rust gates
//! run the identical sample sequences the Python tool did.  (gate1's
//! mismatch count, gate2's random programs, and the corpus verifier's
//! samples are bit-for-bit the same experiments.)

const N: usize = 624;
const M: usize = 397;
const MATRIX_A: u32 = 0x9908_b0df;
const UPPER_MASK: u32 = 0x8000_0000;
const LOWER_MASK: u32 = 0x7fff_ffff;

pub struct Mt19937 {
    mt: [u32; N],
    mti: usize,
}

impl Mt19937 {
    fn init_genrand(s: u32) -> Mt19937 {
        let mut mt = [0u32; N];
        mt[0] = s;
        for i in 1..N {
            mt[i] = 1812433253u32
                .wrapping_mul(mt[i - 1] ^ (mt[i - 1] >> 30))
                .wrapping_add(i as u32);
        }
        Mt19937 { mt, mti: N }
    }

    /// CPython random_seed: split |seed| into little-endian 32-bit words,
    /// then init_by_array
    pub fn seed_int(seed: i64) -> Mt19937 {
        let a = seed.unsigned_abs();
        let mut key = vec![a as u32];
        if a > u32::MAX as u64 {
            key.push((a >> 32) as u32);
        }
        Self::init_by_array(&key)
    }

    pub fn init_by_array(key: &[u32]) -> Mt19937 {
        let mut r = Self::init_genrand(19650239);
        let mut i = 1usize;
        let mut j = 0usize;
        let mut k = std::cmp::max(N, key.len());
        while k > 0 {
            r.mt[i] = (r.mt[i]
                ^ ((r.mt[i - 1] ^ (r.mt[i - 1] >> 30)).wrapping_mul(1664525)))
            .wrapping_add(key[j].wrapping_add(j as u32));
            i += 1;
            j += 1;
            if i >= N {
                r.mt[0] = r.mt[N - 1];
                i = 1;
            }
            if j >= key.len() {
                j = 0;
            }
            k -= 1;
        }
        k = N - 1;
        while k > 0 {
            r.mt[i] = (r.mt[i]
                ^ ((r.mt[i - 1] ^ (r.mt[i - 1] >> 30)).wrapping_mul(1566083941)))
            .wrapping_sub(i as u32);
            i += 1;
            if i >= N {
                r.mt[0] = r.mt[N - 1];
                i = 1;
            }
            k -= 1;
        }
        r.mt[0] = 0x8000_0000;
        r
    }

    pub fn genrand_u32(&mut self) -> u32 {
        if self.mti >= N {
            for kk in 0..N - M {
                let y = (self.mt[kk] & UPPER_MASK) | (self.mt[kk + 1] & LOWER_MASK);
                self.mt[kk] = self.mt[kk + M] ^ (y >> 1) ^ if y & 1 != 0 { MATRIX_A } else { 0 };
            }
            for kk in N - M..N - 1 {
                let y = (self.mt[kk] & UPPER_MASK) | (self.mt[kk + 1] & LOWER_MASK);
                self.mt[kk] = self.mt[kk - (N - M)] ^ (y >> 1)
                    ^ if y & 1 != 0 { MATRIX_A } else { 0 };
            }
            let y = (self.mt[N - 1] & UPPER_MASK) | (self.mt[0] & LOWER_MASK);
            self.mt[N - 1] = self.mt[M - 1] ^ (y >> 1) ^ if y & 1 != 0 { MATRIX_A } else { 0 };
            self.mti = 0;
        }
        let mut y = self.mt[self.mti];
        self.mti += 1;
        y ^= y >> 11;
        y ^= (y << 7) & 0x9d2c_5680;
        y ^= (y << 15) & 0xefc6_0000;
        y ^= y >> 18;
        y
    }

    /// getrandbits(k) for 0 ≤ k ≤ 32 (k=0 returns 0, consumes nothing)
    pub fn getrandbits(&mut self, k: u32) -> u32 {
        if k == 0 {
            return 0;
        }
        self.genrand_u32() >> (32 - k)
    }

    /// CPython random.random(): genrand_res53
    pub fn random(&mut self) -> f64 {
        let a = (self.genrand_u32() >> 5) as f64;
        let b = (self.genrand_u32() >> 6) as f64;
        (a * 67108864.0 + b) / 9007199254740992.0
    }

    /// CPython random.uniform(a, b): a + (b-a) * random()
    pub fn uniform(&mut self, a: f64, b: f64) -> f64 {
        a + (b - a) * self.random()
    }

    /// CPython random._randbelow(n): getrandbits(n.bit_length()) until < n
    fn randbelow(&mut self, n: usize) -> usize {
        assert!(n > 0);
        let k = usize_bit_length(n) as u32;
        loop {
            let r = self.getrandbits(k) as usize;
            if r < n {
                return r;
            }
        }
    }

    /// random.randrange(n) / randrange(a, b) — CPython supports negative
    /// starts: width = stop - start, result = start + _randbelow(width)
    pub fn randrange(&mut self, lo: i64, hi: i64) -> i64 {
        let width = (hi - lo) as usize;
        lo + self.randbelow(width) as i64
    }

    /// random.choice(seq) over a fixed slice (consumes _randbelow(len))
    pub fn choice<T: Clone>(&mut self, seq: &[T]) -> T {
        seq[self.randbelow(seq.len())].clone()
    }
}

fn usize_bit_length(mut n: usize) -> usize {
    let mut b = 0;
    while n > 0 {
        n >>= 1;
        b += 1;
    }
    b
}

/// math.ldexp(x, k): x · 2^k (f64 multiply is exact here — x is a f64 and
/// 2^k a power of two; overflow to inf matches CPython)
pub fn ldexp(x: f64, k: i32) -> f64 {
    x * 2f64.powi(k)
}
