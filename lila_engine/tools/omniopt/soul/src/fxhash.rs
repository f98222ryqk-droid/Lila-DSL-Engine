//! FxHash-rs — the deterministic fixed-key multiply-xor hasher.
//!
//! v2.29 — WHY THIS EXISTS: the eggcore plane ran std's SipHash-1-3 with
//! a RANDOM per-process key on every map operation (the gprofng profile
//! of the alien bench: `RandomState::hash_one` + `Sip13Rounds::write`
//! held a fifth of the whole run). SipHash is DoS-hardened for
//! adversary-controlled keys; every key here is a `(u32, u32)` class
//! pair, a `u64` fold, or a 16-byte `ENode` the engine itself generated
//! — there is no adversary, and the process-level RandomState key was
//! pure latency. The determinism contract only forbids OBSERVABLE map
//! iteration order in result-bearing paths (eggcore keeps none — every
//! result path reads maps by key or walks arenas by id), so a fixed-key
//! hasher is both faster and byte-stable across processes and builds.
//!
//! This is rustc's own FxHash (the `fxhash` crate's algorithm, public
//! domain): add-to-imul-xor with a rotation every 4 rounds. Distribution
//! is more than sufficient for power-of-two table sizing, and identical
//! keys hash identically everywhere — same table layout, same run.

/// the FxHash multiplier (odd, well-spread — the rustc value)
const SEED64: u64 = 0x51_7c_c1_b7_27_22_0a_95;
const SEED32: u32 = 0x9e_37_79_b9;

#[derive(Default, Clone)]
pub struct FxHasher {
    hash: u64,
}

impl FxHasher {
    #[inline]
    fn add(&mut self, word: u64) {
        self.hash = (self.hash.rotate_left(5) ^ word).wrapping_mul(SEED64);
    }
}

impl std::hash::Hasher for FxHasher {
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        // chunks of 8, then 4, then 1 — the exact byte-stream fold fxhash
        // uses (little-endian words; alignment handled by chunks_exact)
        let mut chunks = bytes.chunks_exact(8);
        for c in &mut chunks {
            self.add(u64::from_le_bytes(c.try_into().unwrap()));
        }
        let rem = chunks.remainder();
        if rem.len() >= 4 {
            self.add(u32::from_le_bytes(rem[..4].try_into().unwrap()) as u64);
            let mut i = 4;
            while i < rem.len() {
                self.add(rem[i] as u64);
                i += 1;
            }
        } else {
            for &b in rem {
                self.add(b as u64);
            }
        }
    }
    #[inline]
    fn write_u8(&mut self, v: u8) {
        self.add(v as u64);
    }
    #[inline]
    fn write_u16(&mut self, v: u16) {
        self.add(v as u64);
    }
    #[inline]
    fn write_u32(&mut self, v: u32) {
        self.add(v as u64);
    }
    #[inline]
    fn write_u64(&mut self, v: u64) {
        self.add(v);
    }
    #[inline]
    fn write_usize(&mut self, v: usize) {
        self.add(v as u64);
    }
    #[inline]
    fn write_i32(&mut self, v: i32) {
        self.add(v as u32 as u64);
    }
    #[inline]
    fn write_i64(&mut self, v: i64) {
        self.add(v as u64);
    }
    #[inline]
    fn write_isize(&mut self, v: isize) {
        self.add(v as usize as u64);
    }
    #[inline]
    fn finish(&self) -> u64 {
        self.hash
    }
}

/// the fixed-key builder — no RandomState, no per-process key
#[derive(Default, Clone)]
pub struct FxBuild;

impl std::hash::BuildHasher for FxBuild {
    type Hasher = FxHasher;
    #[inline]
    fn build_hasher(&self) -> FxHasher {
        FxHasher { hash: SEED64 ^ SEED32 as u64 }
    }
}

pub type FxMap<K, V> = std::collections::HashMap<K, V, FxBuild>;
pub type FxSet<K> = std::collections::HashSet<K, FxBuild>;

/// one-shot hash of a hashable value (the `hash_one` replacement)
#[inline]
pub fn fx_hash<T: std::hash::Hash>(v: &T) -> u64 {
    let mut h = FxHasher { hash: SEED64 ^ SEED32 as u64 };
    v.hash(&mut h);
    h.hash
}

/// FxMap constructor with capacity (parity with the std maps it
/// replaces, minus the RandomState)
#[inline]
pub fn fx_map<K, V>(cap: usize) -> FxMap<K, V> {
    FxMap::with_capacity_and_hasher(cap, FxBuild)
}
