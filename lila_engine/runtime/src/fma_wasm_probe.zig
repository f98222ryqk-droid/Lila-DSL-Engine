//! v93 slice 6 — the wasm FMA probe.
//!
//! Built twice by `scripts/test_fma_diff.sh`:
//!   native (zig run)            -> prints the vector table as hex
//!   wasm32-freestanding (zig build-lib + node) -> prints the same table
//!
//! If the two strings differ, the wasm path is not producing the same bits
//! as the native leaf and the gate fails. The probe calls the SAME
//! `ffast.fma` the interpreter, the bridge and both AOT backends call.

const ff = @import("ffast.zig");

pub const Vectors = [_][3]u32{
    .{ 0x3F80_0000, 0x4000_0000, 0x4040_0000 },
    .{ 0x0000_0000, 0xFFFF_FFFF, 0x3F80_0000 },
    .{ 0x3F80_0000, 0x3F80_0001, 0xBF80_0000 },
    .{ 0x4040_0000, 0x3F80_0001, 0xC040_0000 },
    .{ 0x0655_B60A, 0x76A5_C52E, 0x3899_BE40 },
    .{ 0x4449_7706, 0x64B6_95F4, 0x6855_7704 },
    .{ 0x2AAE_913D, 0x7A4E_9E14, 0x30D4_5872 },
    .{ 0x7F80_0000, 0x3F80_0000, 0xFF80_0000 },
};

pub export fn probe_fma(x: u32, y: u32, z: u32) u32 {
    return ff.fma(x, y, z);
}
