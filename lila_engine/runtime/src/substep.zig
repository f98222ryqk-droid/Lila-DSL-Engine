//! v93 slice 7 — sub-steps.
//!
//! `substep(N)` makes one frame run the UPDATE phase N times, with each step
//! standing for dt/N (the engine's implicit frame step is 1/60 s; the fixed
//! dt helper below is Q24.8 of that step, so a cart can read `dt()` and scale
//! its own integration).
//!
//! The default is 1 and NOTHING in a stock build changes it: with N = 1 the
//! engine's update loop runs exactly once per frame — the same instruction
//! sequence, the same bytes, the same state hashes. Only a host that asks for
//! N > 1 (the runner's `--substeps N`) changes the count, so no existing
//! cartridge can see a difference.

const std = @import("std");

/// Default steps per frame. This is the shipped posture.
pub const DEFAULT_N: u32 = 1;
/// Upper bound: a frame may not explode into unbounded work.
pub const MAX_N: u32 = 16;
/// The engine's fixed-point scale (Q24.8): one frame step = 256.
pub const DT_ONE: i32 = 256;

pub var count: u32 = DEFAULT_N;

/// `substep(N)` — ask for N fixed steps per frame. 0 and values above MAX_N
/// are clamped (0 means "the default"), never rejected, so a bad host value
/// cannot stall a frame loop.
pub fn substep(n: u32) void {
    count = if (n == 0) DEFAULT_N else @min(n, MAX_N);
}

/// The active step count (1 by default).
pub fn active() u32 {
    return count;
}

/// The fixed dt of ONE sub-step, Q24.8 of the frame step: 256/N.
pub fn dt() i32 {
    return @divTrunc(DT_ONE, @as(i32, @intCast(count)));
}

/// Reset to the shipped default (cart loads, hosts that share a process).
pub fn reset() void {
    count = DEFAULT_N;
}

/// True when the frame runs more than one step.
pub fn isSubstepped() bool {
    return count > 1;
}
