//! v93 slice 7 — compensated (Kahan) summation.
//!
//! A long sum of small values loses low bits: once the running total is much
//! larger than an addend, the addend's low bits fall off. Kahan's algorithm
//! keeps a compensation term and adds the lost part back, so the error grows
//! with 1e-16-ish rounding rather than with the number of terms.
//!
//! This helper is for NEW accumulators only. No existing cart reaches it, so
//! no state byte and no hash moves. `scripts/test_sector_math.sh` prints the
//! plain error and the Kahan error for the same 1,000,000-term sum.

const std = @import("std");

pub const Kahan = struct {
    sum: f64 = 0.0,
    /// the lost low-order part of the last add
    c: f64 = 0.0,

    pub fn add(self: *Kahan, v: f64) void {
        const y = v - self.c;
        const t = self.sum + y;
        // (t - sum) is what actually landed; y - that is what was lost
        self.c = (t - self.sum) - y;
        self.sum = t;
    }

    pub fn value(self: *const Kahan) f64 {
        return self.sum;
    }

    pub fn reset(self: *Kahan) void {
        self.sum = 0.0;
        self.c = 0.0;
    }
};

/// The same loop without compensation — the reference the gate compares to.
pub fn plainSum(values: []const f64) f64 {
    var s: f64 = 0.0;
    for (values) |v| s += v;
    return s;
}

pub fn kahanSum(values: []const f64) f64 {
    var k = Kahan{};
    for (values) |v| k.add(v);
    return k.value();
}

/// Exact total of the same values, computed in f128 where the platform has
/// it (x86-64 does). Used only by tests to have a truthful reference.
pub fn exactSum(values: []const f64) f128 {
    var s: f128 = 0;
    for (values) |v| s += @as(f128, v);
    return s;
}
