//! v93 slice 6 — the native twin of `fma_wasm_probe.zig`.
//!
//! The gate runs this natively and the SAME export table through node on
//! wasm32; the two printed tables must be byte-identical strings.
//! Kept in its own file so the wasm module carries no std/IO dependency.

const std = @import("std");
const probe = @import("fma_wasm_probe.zig");

pub fn main() void {
    for (probe.Vectors) |v| {
        std.debug.print("{X:0>8}\n", .{probe.probe_fma(v[0], v[1], v[2])});
    }
}
