//! v2.34 WASM plane — the clock shim. wasm32-unknown-unknown has NO
//! wall clock (std::time::Instant::now is unimplemented and panics
//! there). Native builds forward to the real std::time::Instant
//! bit-for-bit; wasm builds substitute a monotone fake whose elapsed()
//! is always zero — every timing note prints 0.0ms and stats.ms is 0.
//!
//! The engine's CORRECTNESS never consults the clock (the deadline fuse
//! in eggcore is wasm-disabled and every saturation loop is CAP-bounded
//! by construction), so outputs are identical between the planes; only
//! the informational millisecond fields differ. The browser demo pins
//! this in its parity check (ms scrubbed).
//!
//! Duration is re-exported as-is: the wasm fake only needs `now()`.
#[cfg(target_arch = "wasm32")]
pub use std::time::Duration;

#[cfg(target_arch = "wasm32")]
#[derive(Clone, Copy)]
pub struct Instant;

#[cfg(target_arch = "wasm32")]
impl Instant {
    pub fn now() -> Self { Instant }
    pub fn elapsed(&self) -> Duration { Duration::from_millis(0) }
}

#[cfg(target_arch = "wasm32")]
impl core::ops::Add<Duration> for Instant {
    type Output = Instant;
    fn add(self, _: Duration) -> Instant { Instant }
}

#[cfg(target_arch = "wasm32")]
impl core::ops::Sub<Instant> for Instant {
    type Output = Duration;
    fn sub(self, _: Instant) -> Duration { Duration::from_millis(0) }
}

/// ordering on the fake clock: never tripped (the fuse stays off — the
/// CAPs are the only stop on wasm, and every loop is CAP-bounded)
#[cfg(target_arch = "wasm32")]
impl core::cmp::PartialOrd for Instant {
    fn partial_cmp(&self, _: &Self) -> Option<core::cmp::Ordering> {
        Some(core::cmp::Ordering::Equal)
    }
}

#[cfg(target_arch = "wasm32")]
impl core::cmp::PartialEq for Instant {
    fn eq(&self, _: &Self) -> bool { true }
}

#[cfg(target_arch = "wasm32")]
impl core::cmp::Eq for Instant {}

#[cfg(not(target_arch = "wasm32"))]
pub use std::time::{Duration, Instant};
