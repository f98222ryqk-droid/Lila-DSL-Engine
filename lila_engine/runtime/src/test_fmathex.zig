// F2 kernel tests: golden bit snapshots for all 17 ops in both widths plus
// NaN canonicalization and edge behavior. Accuracy against mpmath is checked
// separately by scripts/fmathex_ulp.py (>=20,000 inputs/op); bit identity
// across VM/C AOT/LLVM AOT/Wasm is checked by demo/fmathex_probe.lila and the
// Wasm probe in scripts/test_fmathex.sh. A golden mismatch prints MISMATCH; a
// non-canonical NaN prints NaN check failed (the gate's sabotage legs assert
// both fire with rc=1).
const std = @import("std");
const ev = @import("fmathex_eval.zig");

const NAN64: u64 = 0x7FF8_0000_0000_0000;
const NAN32: u32 = 0x7FC0_0000;

const GOLD64 = [_]struct { op: u32, a: u64, b: u64, want: u64 }{
    .{ .op = 32, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 32, .a = 0x8000000000000000, .b = 0x0, .want = 0x8000000000000000 },
    .{ .op = 32, .a = 0x3FE0000000000000, .b = 0x0, .want = 0x3FDEAEE8744B05F0 },
    .{ .op = 32, .a = 0x3FF0000000000000, .b = 0x0, .want = 0x3FEAED548F090CEE },
    .{ .op = 32, .a = 0x4000000000000000, .b = 0x0, .want = 0x3FED18F6EAD1B446 },
    .{ .op = 32, .a = 0xC024000000000000, .b = 0x0, .want = 0x3FE1689EF5F34F52 },
    .{ .op = 32, .a = 0x430C6BF526340000, .b = 0x0, .want = 0x3FEB76F88136CEBA },
    .{ .op = 32, .a = 0x7FF0000000000000, .b = 0x0, .want = 0x7FF8000000000000 },
    .{ .op = 33, .a = 0x0, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 33, .a = 0x8000000000000000, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 33, .a = 0x3FE0000000000000, .b = 0x0, .want = 0x3FEC1528065B7D50 },
    .{ .op = 33, .a = 0x3FF0000000000000, .b = 0x0, .want = 0x3FE14A280FB5068C },
    .{ .op = 33, .a = 0x4000000000000000, .b = 0x0, .want = 0xBFDAA22657537205 },
    .{ .op = 33, .a = 0xC024000000000000, .b = 0x0, .want = 0xBFEAD9AC890C6B1F },
    .{ .op = 33, .a = 0x430C6BF526340000, .b = 0x0, .want = 0xBFE06C154609D33F },
    .{ .op = 33, .a = 0x7FF0000000000000, .b = 0x0, .want = 0x7FF8000000000000 },
    .{ .op = 34, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 34, .a = 0x8000000000000000, .b = 0x0, .want = 0x8000000000000000 },
    .{ .op = 34, .a = 0x3FE0000000000000, .b = 0x0, .want = 0x3FE17B4F5BF3474A },
    .{ .op = 34, .a = 0x3FF0000000000000, .b = 0x0, .want = 0x3FF8EB245CBEE3A6 },
    .{ .op = 34, .a = 0x4000000000000000, .b = 0x0, .want = 0xC0017AF62E0950F8 },
    .{ .op = 34, .a = 0xC024000000000000, .b = 0x0, .want = 0xBFE4BF5F34BE3782 },
    .{ .op = 34, .a = 0x430C6BF526340000, .b = 0x0, .want = 0xBFFAC23600A95BE4 },
    .{ .op = 34, .a = 0x7FF0000000000000, .b = 0x0, .want = 0x7FF8000000000000 },
    .{ .op = 35, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 35, .a = 0x8000000000000000, .b = 0x0, .want = 0x8000000000000000 },
    .{ .op = 35, .a = 0xBFF0000000000000, .b = 0x0, .want = 0xBFF921FB54442D18 },
    .{ .op = 35, .a = 0x3FF0000000000000, .b = 0x0, .want = 0x3FF921FB54442D18 },
    .{ .op = 35, .a = 0xBFE8000000000000, .b = 0x0, .want = 0xBFEB235315C680DC },
    .{ .op = 35, .a = 0x3FD0000000000000, .b = 0x0, .want = 0x3FD02BE9CE0B87CD },
    .{ .op = 35, .a = 0x3FE8000000000000, .b = 0x0, .want = 0x3FEB235315C680DC },
    .{ .op = 35, .a = 0x4000000000000000, .b = 0x0, .want = 0x7FF8000000000000 },
    .{ .op = 36, .a = 0x0, .b = 0x0, .want = 0x3FF921FB54442D18 },
    .{ .op = 36, .a = 0x8000000000000000, .b = 0x0, .want = 0x3FF921FB54442D18 },
    .{ .op = 36, .a = 0xBFF0000000000000, .b = 0x0, .want = 0x400921FB54442D18 },
    .{ .op = 36, .a = 0x3FF0000000000000, .b = 0x0, .want = 0x0 },
    .{ .op = 36, .a = 0xBFE8000000000000, .b = 0x0, .want = 0x400359D26F93B6C3 },
    .{ .op = 36, .a = 0x3FD0000000000000, .b = 0x0, .want = 0x3FF51700E0C14B25 },
    .{ .op = 36, .a = 0x3FE8000000000000, .b = 0x0, .want = 0x3FE720A392C1D955 },
    .{ .op = 36, .a = 0x4000000000000000, .b = 0x0, .want = 0x7FF8000000000000 },
    .{ .op = 37, .a = 0xBFF0000000000000, .b = 0x3FF0000000000000, .want = 0xBFE921FB54442D18 },
    .{ .op = 37, .a = 0x3FF0000000000000, .b = 0xBFF0000000000000, .want = 0x4002D97C7F3321D2 },
    .{ .op = 37, .a = 0x3FE0000000000000, .b = 0xBFE0000000000000, .want = 0x4002D97C7F3321D2 },
    .{ .op = 37, .a = 0xC008000000000000, .b = 0x4010000000000000, .want = 0xBFE4978FA3269EE1 },
    .{ .op = 37, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 37, .a = 0x0, .b = 0x8000000000000000, .want = 0x400921FB54442D18 },
    .{ .op = 37, .a = 0x8000000000000000, .b = 0x0, .want = 0x8000000000000000 },
    .{ .op = 37, .a = 0x8000000000000000, .b = 0x8000000000000000, .want = 0xC00921FB54442D18 },
    .{ .op = 37, .a = 0x7FF0000000000000, .b = 0x7FF0000000000000, .want = 0x3FE921FB54442D18 },
    .{ .op = 37, .a = 0x7FF0000000000000, .b = 0xFFF0000000000000, .want = 0x4002D97C7F3321D2 },
    .{ .op = 38, .a = 0x0, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 38, .a = 0x8000000000000000, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 38, .a = 0xC024000000000000, .b = 0x0, .want = 0x3F07CD79B5647C9B },
    .{ .op = 38, .a = 0xBFF0000000000000, .b = 0x0, .want = 0x3FD78B56362CEF38 },
    .{ .op = 38, .a = 0x3FE0000000000000, .b = 0x0, .want = 0x3FFA61298E1E069C },
    .{ .op = 38, .a = 0x4000000000000000, .b = 0x0, .want = 0x401D8E64B8D4DDAE },
    .{ .op = 38, .a = 0x4024000000000000, .b = 0x0, .want = 0x40D5829DCF950560 },
    .{ .op = 38, .a = 0x4086300000000000, .b = 0x0, .want = 0x7FF0000000000000 },
    .{ .op = 39, .a = 0x0, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 39, .a = 0x8000000000000000, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 39, .a = 0xC024000000000000, .b = 0x0, .want = 0x3F50000000000000 },
    .{ .op = 39, .a = 0xBFF0000000000000, .b = 0x0, .want = 0x3FE0000000000000 },
    .{ .op = 39, .a = 0x3FE0000000000000, .b = 0x0, .want = 0x3FF6A09E667F3BCD },
    .{ .op = 39, .a = 0x4000000000000000, .b = 0x0, .want = 0x4010000000000000 },
    .{ .op = 39, .a = 0x4024000000000000, .b = 0x0, .want = 0x4090000000000000 },
    .{ .op = 39, .a = 0x4090000000000000, .b = 0x0, .want = 0x7FF0000000000000 },
    .{ .op = 40, .a = 0x0, .b = 0x0, .want = 0xFFF0000000000000 },
    .{ .op = 40, .a = 0x8000000000000000, .b = 0x0, .want = 0xFFF0000000000000 },
    .{ .op = 40, .a = 0x3FC0000000000000, .b = 0x0, .want = 0xC000A2B23F3BAB73 },
    .{ .op = 40, .a = 0x3FE0000000000000, .b = 0x0, .want = 0xBFE62E42FEFA39EF },
    .{ .op = 40, .a = 0x3FF0000000000000, .b = 0x0, .want = 0x0 },
    .{ .op = 40, .a = 0x4000000000000000, .b = 0x0, .want = 0x3FE62E42FEFA39EF },
    .{ .op = 40, .a = 0x4059000000000000, .b = 0x0, .want = 0x40126BB1BBB55516 },
    .{ .op = 40, .a = 0xBFF0000000000000, .b = 0x0, .want = 0x7FF8000000000000 },
    .{ .op = 41, .a = 0x0, .b = 0x0, .want = 0xFFF0000000000000 },
    .{ .op = 41, .a = 0x8000000000000000, .b = 0x0, .want = 0xFFF0000000000000 },
    .{ .op = 41, .a = 0x3FC0000000000000, .b = 0x0, .want = 0xC008000000000000 },
    .{ .op = 41, .a = 0x3FE0000000000000, .b = 0x0, .want = 0xBFF0000000000000 },
    .{ .op = 41, .a = 0x3FF0000000000000, .b = 0x0, .want = 0x0 },
    .{ .op = 41, .a = 0x4000000000000000, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 41, .a = 0x4059000000000000, .b = 0x0, .want = 0x401A934F0979A371 },
    .{ .op = 41, .a = 0xBFF0000000000000, .b = 0x0, .want = 0x7FF8000000000000 },
    .{ .op = 42, .a = 0x4000000000000000, .b = 0x4024000000000000, .want = 0x4090000000000000 },
    .{ .op = 42, .a = 0x3FE0000000000000, .b = 0xC000000000000000, .want = 0x4010000000000000 },
    .{ .op = 42, .a = 0x3FF8000000000000, .b = 0x3FE0000000000000, .want = 0x3FF3988E1409212E },
    .{ .op = 42, .a = 0xC000000000000000, .b = 0x4008000000000000, .want = 0xC020000000000000 },
    .{ .op = 42, .a = 0x4024000000000000, .b = 0x3FD3333333333333, .want = 0x3FFFEC982D5BB8AF },
    .{ .op = 42, .a = 0xBFF0000000000000, .b = 0x7FF0000000000000, .want = 0x3FF0000000000000 },
    .{ .op = 42, .a = 0x7FF8000000000000, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 42, .a = 0x0, .b = 0xBFF0000000000000, .want = 0x7FF0000000000000 },
    .{ .op = 43, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 43, .a = 0x8000000000000000, .b = 0x0, .want = 0x8000000000000000 },
    .{ .op = 43, .a = 0xC008000000000000, .b = 0x0, .want = 0xC0240926E70949AE },
    .{ .op = 43, .a = 0xBFE0000000000000, .b = 0x0, .want = 0xBFE0ACD00FE63B97 },
    .{ .op = 43, .a = 0x3FE0000000000000, .b = 0x0, .want = 0x3FE0ACD00FE63B97 },
    .{ .op = 43, .a = 0x4008000000000000, .b = 0x0, .want = 0x40240926E70949AE },
    .{ .op = 43, .a = 0x4086300000000000, .b = 0x0, .want = 0x7FE3E21A464507F9 },
    .{ .op = 44, .a = 0x0, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 44, .a = 0x8000000000000000, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 44, .a = 0xC008000000000000, .b = 0x0, .want = 0x402422A497D6185E },
    .{ .op = 44, .a = 0xBFE0000000000000, .b = 0x0, .want = 0x3FF20AC1862AE8D0 },
    .{ .op = 44, .a = 0x3FE0000000000000, .b = 0x0, .want = 0x3FF20AC1862AE8D0 },
    .{ .op = 44, .a = 0x4008000000000000, .b = 0x0, .want = 0x402422A497D6185E },
    .{ .op = 44, .a = 0x4086300000000000, .b = 0x0, .want = 0x7FE3E21A464507F9 },
    .{ .op = 45, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 45, .a = 0x8000000000000000, .b = 0x0, .want = 0x8000000000000000 },
    .{ .op = 45, .a = 0xC008000000000000, .b = 0x0, .want = 0xBFEFD77D111A0B00 },
    .{ .op = 45, .a = 0xBFE0000000000000, .b = 0x0, .want = 0xBFDD9353D7568AF3 },
    .{ .op = 45, .a = 0x3FE0000000000000, .b = 0x0, .want = 0x3FDD9353D7568AF3 },
    .{ .op = 45, .a = 0x4008000000000000, .b = 0x0, .want = 0x3FEFD77D111A0B00 },
    .{ .op = 45, .a = 0x7FF0000000000000, .b = 0x0, .want = 0x3FF0000000000000 },
    .{ .op = 45, .a = 0xFFF0000000000000, .b = 0x0, .want = 0xBFF0000000000000 },
    .{ .op = 46, .a = 0x4008000000000000, .b = 0x4010000000000000, .want = 0x4014000000000000 },
    .{ .op = 46, .a = 0x4014000000000000, .b = 0x4028000000000000, .want = 0x402A000000000000 },
    .{ .op = 46, .a = 0xC008000000000000, .b = 0x4010000000000000, .want = 0x4014000000000000 },
    .{ .op = 46, .a = 0x7FF0000000000000, .b = 0x7FF8000000000000, .want = 0x7FF0000000000000 },
    .{ .op = 46, .a = 0x0, .b = 0x8000000000000000, .want = 0x0 },
    .{ .op = 47, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 47, .a = 0x8000000000000000, .b = 0x0, .want = 0x8000000000000000 },
    .{ .op = 47, .a = 0xC03B000000000000, .b = 0x0, .want = 0xC008000000000000 },
    .{ .op = 47, .a = 0xBFC0000000000000, .b = 0x0, .want = 0xBFE0000000000000 },
    .{ .op = 47, .a = 0x3FC0000000000000, .b = 0x0, .want = 0x3FE0000000000000 },
    .{ .op = 47, .a = 0x403B000000000000, .b = 0x0, .want = 0x4008000000000000 },
    .{ .op = 47, .a = 0x7FF0000000000000, .b = 0x0, .want = 0x7FF0000000000000 },
    .{ .op = 47, .a = 0xFFF0000000000000, .b = 0x0, .want = 0xFFF0000000000000 },
    .{ .op = 48, .a = 0x4014000000000000, .b = 0x4000000000000000, .want = 0x3FF0000000000000 },
    .{ .op = 48, .a = 0xC014000000000000, .b = 0x4000000000000000, .want = 0xBFF0000000000000 },
    .{ .op = 48, .a = 0x4014000000000000, .b = 0xC000000000000000, .want = 0x3FF0000000000000 },
    .{ .op = 48, .a = 0xC014000000000000, .b = 0xC000000000000000, .want = 0xBFF0000000000000 },
    .{ .op = 48, .a = 0x3FF3C083126E978D, .b = 0x3FB999999999999A, .want = 0x3FA1A9FBE76C8B30 },
    .{ .op = 48, .a = 0x3FF0000000000000, .b = 0x0, .want = 0x7FF8000000000000 },
};
const GOLD32 = [_]struct { op: u32, a: u64, b: u64, want: u64 }{
    .{ .op = 15, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 15, .a = 0x80000000, .b = 0x0, .want = 0x80000000 },
    .{ .op = 15, .a = 0x3F000000, .b = 0x0, .want = 0x3EF57744 },
    .{ .op = 15, .a = 0x3F800000, .b = 0x0, .want = 0x3F576AA4 },
    .{ .op = 15, .a = 0x40000000, .b = 0x0, .want = 0x3F68C7B7 },
    .{ .op = 15, .a = 0xC1200000, .b = 0x0, .want = 0x3F0B44F8 },
    .{ .op = 15, .a = 0x58635FA9, .b = 0x0, .want = 0x3F7E933F },
    .{ .op = 15, .a = 0x7F800000, .b = 0x0, .want = 0x7FC00000 },
    .{ .op = 16, .a = 0x0, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 16, .a = 0x80000000, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 16, .a = 0x3F000000, .b = 0x0, .want = 0x3F60A940 },
    .{ .op = 16, .a = 0x3F800000, .b = 0x0, .want = 0x3F0A5140 },
    .{ .op = 16, .a = 0x40000000, .b = 0x0, .want = 0xBED51133 },
    .{ .op = 16, .a = 0xC1200000, .b = 0x0, .want = 0xBF56CD64 },
    .{ .op = 16, .a = 0x58635FA9, .b = 0x0, .want = 0x3DD7C630 },
    .{ .op = 16, .a = 0x7F800000, .b = 0x0, .want = 0x7FC00000 },
    .{ .op = 17, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 17, .a = 0x80000000, .b = 0x0, .want = 0x80000000 },
    .{ .op = 17, .a = 0x3F000000, .b = 0x0, .want = 0x3F0BDA7B },
    .{ .op = 17, .a = 0x3F800000, .b = 0x0, .want = 0x3FC75923 },
    .{ .op = 17, .a = 0x40000000, .b = 0x0, .want = 0xC00BD7B1 },
    .{ .op = 17, .a = 0xC1200000, .b = 0x0, .want = 0xBF25FAFA },
    .{ .op = 17, .a = 0x58635FA9, .b = 0x0, .want = 0x4117046B },
    .{ .op = 17, .a = 0x7F800000, .b = 0x0, .want = 0x7FC00000 },
    .{ .op = 18, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 18, .a = 0x80000000, .b = 0x0, .want = 0x80000000 },
    .{ .op = 18, .a = 0xBF800000, .b = 0x0, .want = 0xBFC90FDB },
    .{ .op = 18, .a = 0x3F800000, .b = 0x0, .want = 0x3FC90FDB },
    .{ .op = 18, .a = 0xBF400000, .b = 0x0, .want = 0xBF591A99 },
    .{ .op = 18, .a = 0x3E800000, .b = 0x0, .want = 0x3E815F4E },
    .{ .op = 18, .a = 0x3F400000, .b = 0x0, .want = 0x3F591A99 },
    .{ .op = 18, .a = 0x40000000, .b = 0x0, .want = 0x7FC00000 },
    .{ .op = 19, .a = 0x0, .b = 0x0, .want = 0x3FC90FDB },
    .{ .op = 19, .a = 0x80000000, .b = 0x0, .want = 0x3FC90FDB },
    .{ .op = 19, .a = 0xBF800000, .b = 0x0, .want = 0x40490FDB },
    .{ .op = 19, .a = 0x3F800000, .b = 0x0, .want = 0x0 },
    .{ .op = 19, .a = 0xBF400000, .b = 0x0, .want = 0x401ACE93 },
    .{ .op = 19, .a = 0x3E800000, .b = 0x0, .want = 0x3FA8B807 },
    .{ .op = 19, .a = 0x3F400000, .b = 0x0, .want = 0x3F39051D },
    .{ .op = 19, .a = 0x40000000, .b = 0x0, .want = 0x7FC00000 },
    .{ .op = 20, .a = 0xBF800000, .b = 0x3F800000, .want = 0xBF490FDB },
    .{ .op = 20, .a = 0x3F800000, .b = 0xBF800000, .want = 0x4016CBE4 },
    .{ .op = 20, .a = 0x3F000000, .b = 0xBF000000, .want = 0x4016CBE4 },
    .{ .op = 20, .a = 0xC0400000, .b = 0x40800000, .want = 0xBF24BC7D },
    .{ .op = 20, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 20, .a = 0x0, .b = 0x80000000, .want = 0x40490FDB },
    .{ .op = 20, .a = 0x80000000, .b = 0x0, .want = 0x80000000 },
    .{ .op = 20, .a = 0x80000000, .b = 0x80000000, .want = 0xC0490FDB },
    .{ .op = 20, .a = 0x7F800000, .b = 0x7F800000, .want = 0x3F490FDB },
    .{ .op = 20, .a = 0x7F800000, .b = 0xFF800000, .want = 0x4016CBE4 },
    .{ .op = 21, .a = 0x0, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 21, .a = 0x80000000, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 21, .a = 0xC1200000, .b = 0x0, .want = 0x383E6BCE },
    .{ .op = 21, .a = 0xBF800000, .b = 0x0, .want = 0x3EBC5AB2 },
    .{ .op = 21, .a = 0x3F000000, .b = 0x0, .want = 0x3FD3094C },
    .{ .op = 21, .a = 0x40000000, .b = 0x0, .want = 0x40EC7326 },
    .{ .op = 21, .a = 0x41200000, .b = 0x0, .want = 0x46AC14EE },
    .{ .op = 21, .a = 0x44318000, .b = 0x0, .want = 0x7F800000 },
    .{ .op = 22, .a = 0x0, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 22, .a = 0x80000000, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 22, .a = 0xC1200000, .b = 0x0, .want = 0x3A800000 },
    .{ .op = 22, .a = 0xBF800000, .b = 0x0, .want = 0x3F000000 },
    .{ .op = 22, .a = 0x3F000000, .b = 0x0, .want = 0x3FB504F3 },
    .{ .op = 22, .a = 0x40000000, .b = 0x0, .want = 0x40800000 },
    .{ .op = 22, .a = 0x41200000, .b = 0x0, .want = 0x44800000 },
    .{ .op = 22, .a = 0x44800000, .b = 0x0, .want = 0x7F800000 },
    .{ .op = 23, .a = 0x0, .b = 0x0, .want = 0xFF800000 },
    .{ .op = 23, .a = 0x80000000, .b = 0x0, .want = 0xFF800000 },
    .{ .op = 23, .a = 0x3E000000, .b = 0x0, .want = 0xC0051592 },
    .{ .op = 23, .a = 0x3F000000, .b = 0x0, .want = 0xBF317218 },
    .{ .op = 23, .a = 0x3F800000, .b = 0x0, .want = 0x0 },
    .{ .op = 23, .a = 0x40000000, .b = 0x0, .want = 0x3F317218 },
    .{ .op = 23, .a = 0x42C80000, .b = 0x0, .want = 0x40935D8E },
    .{ .op = 23, .a = 0xBF800000, .b = 0x0, .want = 0x7FC00000 },
    .{ .op = 24, .a = 0x0, .b = 0x0, .want = 0xFF800000 },
    .{ .op = 24, .a = 0x80000000, .b = 0x0, .want = 0xFF800000 },
    .{ .op = 24, .a = 0x3E000000, .b = 0x0, .want = 0xC0400000 },
    .{ .op = 24, .a = 0x3F000000, .b = 0x0, .want = 0xBF800000 },
    .{ .op = 24, .a = 0x3F800000, .b = 0x0, .want = 0x0 },
    .{ .op = 24, .a = 0x40000000, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 24, .a = 0x42C80000, .b = 0x0, .want = 0x40D49A78 },
    .{ .op = 24, .a = 0xBF800000, .b = 0x0, .want = 0x7FC00000 },
    .{ .op = 25, .a = 0x40000000, .b = 0x41200000, .want = 0x44800000 },
    .{ .op = 25, .a = 0x3F000000, .b = 0xC0000000, .want = 0x40800000 },
    .{ .op = 25, .a = 0x3FC00000, .b = 0x3F000000, .want = 0x3F9CC471 },
    .{ .op = 25, .a = 0xC0000000, .b = 0x40400000, .want = 0xC1000000 },
    .{ .op = 25, .a = 0x41200000, .b = 0x3E99999A, .want = 0x3FFF64C2 },
    .{ .op = 25, .a = 0xBF800000, .b = 0x7F800000, .want = 0x3F800000 },
    .{ .op = 25, .a = 0x7FC00000, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 25, .a = 0x0, .b = 0xBF800000, .want = 0x7F800000 },
    .{ .op = 26, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 26, .a = 0x80000000, .b = 0x0, .want = 0x80000000 },
    .{ .op = 26, .a = 0xC0400000, .b = 0x0, .want = 0xC1204937 },
    .{ .op = 26, .a = 0xBF000000, .b = 0x0, .want = 0xBF056680 },
    .{ .op = 26, .a = 0x3F000000, .b = 0x0, .want = 0x3F056680 },
    .{ .op = 26, .a = 0x40400000, .b = 0x0, .want = 0x41204937 },
    .{ .op = 26, .a = 0x44318000, .b = 0x0, .want = 0x7F800000 },
    .{ .op = 27, .a = 0x0, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 27, .a = 0x80000000, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 27, .a = 0xC0400000, .b = 0x0, .want = 0x41211525 },
    .{ .op = 27, .a = 0xBF000000, .b = 0x0, .want = 0x3F90560C },
    .{ .op = 27, .a = 0x3F000000, .b = 0x0, .want = 0x3F90560C },
    .{ .op = 27, .a = 0x40400000, .b = 0x0, .want = 0x41211525 },
    .{ .op = 27, .a = 0x44318000, .b = 0x0, .want = 0x7F800000 },
    .{ .op = 28, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 28, .a = 0x80000000, .b = 0x0, .want = 0x80000000 },
    .{ .op = 28, .a = 0xC0400000, .b = 0x0, .want = 0xBF7EBBE9 },
    .{ .op = 28, .a = 0xBF000000, .b = 0x0, .want = 0xBEEC9A9F },
    .{ .op = 28, .a = 0x3F000000, .b = 0x0, .want = 0x3EEC9A9F },
    .{ .op = 28, .a = 0x40400000, .b = 0x0, .want = 0x3F7EBBE9 },
    .{ .op = 28, .a = 0x7F800000, .b = 0x0, .want = 0x3F800000 },
    .{ .op = 28, .a = 0xFF800000, .b = 0x0, .want = 0xBF800000 },
    .{ .op = 29, .a = 0x40400000, .b = 0x40800000, .want = 0x40A00000 },
    .{ .op = 29, .a = 0x40A00000, .b = 0x41400000, .want = 0x41500000 },
    .{ .op = 29, .a = 0xC0400000, .b = 0x40800000, .want = 0x40A00000 },
    .{ .op = 29, .a = 0x7F800000, .b = 0x7FC00000, .want = 0x7F800000 },
    .{ .op = 29, .a = 0x0, .b = 0x80000000, .want = 0x0 },
    .{ .op = 30, .a = 0x0, .b = 0x0, .want = 0x0 },
    .{ .op = 30, .a = 0x80000000, .b = 0x0, .want = 0x80000000 },
    .{ .op = 30, .a = 0xC1D80000, .b = 0x0, .want = 0xC0400000 },
    .{ .op = 30, .a = 0xBE000000, .b = 0x0, .want = 0xBF000000 },
    .{ .op = 30, .a = 0x3E000000, .b = 0x0, .want = 0x3F000000 },
    .{ .op = 30, .a = 0x41D80000, .b = 0x0, .want = 0x40400000 },
    .{ .op = 30, .a = 0x7F800000, .b = 0x0, .want = 0x7F800000 },
    .{ .op = 30, .a = 0xFF800000, .b = 0x0, .want = 0xFF800000 },
    .{ .op = 31, .a = 0x40A00000, .b = 0x40000000, .want = 0x3F800000 },
    .{ .op = 31, .a = 0xC0A00000, .b = 0x40000000, .want = 0xBF800000 },
    .{ .op = 31, .a = 0x40A00000, .b = 0xC0000000, .want = 0x3F800000 },
    .{ .op = 31, .a = 0xC0A00000, .b = 0xC0000000, .want = 0xBF800000 },
    .{ .op = 31, .a = 0x3F9E0419, .b = 0x3DCCCCCD, .want = 0x3D0D4FE8 },
    .{ .op = 31, .a = 0x3F800000, .b = 0x0, .want = 0x7FC00000 },
};

fn isNan64(b: u64) bool {
    return (b & 0x7FF0_0000_0000_0000) == 0x7FF0_0000_0000_0000 and (b & 0x000F_FFFF_FFFF_FFFF) != 0;
}
fn isNan32(b: u32) bool {
    return (b & 0x7F80_0000) == 0x7F80_0000 and (b & 0x007F_FFFF) != 0;
}

test "F2 golden bits all ops f64/f32" {
    for (GOLD64) |g| {
        const got = ev.eval(g.op, g.a, g.b);
        if (got != g.want) {
            std.debug.print("MISMATCH f64 op={d} a=0x{x} b=0x{x} want=0x{x} got=0x{x}\n", .{ g.op, g.a, g.b, g.want, got });
        }
        try std.testing.expectEqual(g.want, got);
    }
    for (GOLD32) |g| {
        const got = ev.eval(g.op, g.a, g.b) & 0xFFFF_FFFF;
        if (got != g.want) {
            std.debug.print("MISMATCH f32 op={d} a=0x{x} b=0x{x} want=0x{x} got=0x{x}\n", .{ g.op, g.a, g.b, g.want, got });
        }
        try std.testing.expectEqual(g.want, got);
    }
}

test "F2 canonical NaN for every op, both widths" {
    const nans64 = [_]u64{ 0x7FF0_0000_0000_0001, 0xFFF0_0000_0000_0001, 0x7FF8_0000_0000_0000, 0xFFF8_1234_5678_9ABC, 0x7FFF_FFFF_FFFF_FFFF };
    const two64: u64 = @bitCast(@as(f64, 2.0));
    var op: u32 = 15;
    while (op <= 48) : (op += 1) {
        const is32 = op < 32;
        const is_binary = if (is32) (op == 20 or op == 25 or op == 29 or op == 31) else (op == 37 or op == 42 or op == 46 or op == 48);
        for (nans64) |n64| {
            const n = if (is32) @as(u64, @as(u32, @truncate(n64 | 0x7FC0_0000))) else n64;
            const two = if (is32) @as(u64, 0x4000_0000) else two64;
            const got_a = ev.eval(op, n, two);
            const got_b = ev.eval(op, two, n);
            if (is32) {
                const ga: u32 = @truncate(got_a);
                const gb: u32 = @truncate(got_b);
                if (!isNan32(ga) or ga != NAN32) {
                    std.debug.print("NaN check failed f32 op={d} a-nan got=0x{x}\n", .{ op, ga });
                    return error.NanNotCanonical;
                }
                if (is_binary and (!isNan32(gb) or gb != NAN32)) {
                    std.debug.print("NaN check failed f32 op={d} b-nan got=0x{x}\n", .{ op, gb });
                    return error.NanNotCanonical;
                }
            } else {
                if (!isNan64(got_a) or got_a != NAN64) {
                    std.debug.print("NaN check failed f64 op={d} a-nan got=0x{x}\n", .{ op, got_a });
                    return error.NanNotCanonical;
                }
                if (is_binary and (!isNan64(got_b) or got_b != NAN64)) {
                    std.debug.print("NaN check failed f64 op={d} b-nan got=0x{x}\n", .{ op, got_b });
                    return error.NanNotCanonical;
                }
            }
        }
    }
    // domain-invalid -> canonical NaN
    const domain64 = [_]struct { op: u32, a: u64, b: u64 }{
        .{ .op = 35, .a = @bitCast(@as(f64, 2.0)), .b = 0 }, // asin(2)
        .{ .op = 36, .a = @bitCast(@as(f64, -2.0)), .b = 0 }, // acos(-2)
        .{ .op = 40, .a = @bitCast(@as(f64, -1.0)), .b = 0 }, // log(-1)
        .{ .op = 41, .a = @bitCast(@as(f64, -1.0)), .b = 0 }, // log2(-1)
        .{ .op = 42, .a = @bitCast(@as(f64, -2.0)), .b = @bitCast(@as(f64, 0.5)) }, // pow(-2,0.5)
        .{ .op = 48, .a = @bitCast(@as(f64, 1.0)), .b = 0 }, // fmod(1,0)
        .{ .op = 32, .a = 0x7FF0_0000_0000_0000, .b = 0 }, // sin(inf)
        .{ .op = 33, .a = 0x7FF0_0000_0000_0000, .b = 0 }, // cos(inf)
    };
    for (domain64) |d| {
        const got = ev.eval(d.op, d.a, d.b);
        if (!isNan64(got) or got != NAN64) {
            std.debug.print("NaN check failed f64 domain op={d} got=0x{x}\n", .{ d.op, got });
            return error.NanNotCanonical;
        }
    }
}

test "F2 signed zero and edge specials" {
    const pz64: u64 = 0;
    const nz64: u64 = 0x8000_0000_0000_0000;
    const one64: u64 = @bitCast(@as(f64, 1.0));
    const mone64: u64 = @bitCast(@as(f64, -1.0));
    try std.testing.expectEqual(nz64, ev.eval(32, nz64, 0)); // sin(-0)
    try std.testing.expectEqual(pz64, ev.eval(32, pz64, 0)); // sin(+0)
    try std.testing.expectEqual(nz64, ev.eval(34, nz64, 0)); // tan(-0)
    try std.testing.expectEqual(one64, ev.eval(33, nz64, 0)); // cos(-0)=1
    try std.testing.expectEqual(nz64, ev.eval(35, nz64, 0)); // asin(-0)
    try std.testing.expectEqual(pz64, ev.eval(36, one64, 0)); // acos(1)=+0
    try std.testing.expectEqual(nz64, ev.eval(37, nz64, 0)); // atan2(-0,+0)
    try std.testing.expectEqual(0x4009_21FB_5444_2D18, ev.eval(37, pz64, mone64)); // atan2(+0,-1)=+pi
    try std.testing.expectEqual(0x3FF0_0000_0000_0000, ev.eval(38, pz64, 0)); // exp(0)=1
    try std.testing.expectEqual(pz64, ev.eval(38, 0xFFF0_0000_0000_0000, 0)); // exp(-inf)=+0
    try std.testing.expectEqual(0xFFF0_0000_0000_0000, ev.eval(40, pz64, 0)); // log(+0)=-inf
    try std.testing.expectEqual(pz64, ev.eval(40, one64, 0)); // log(1)=+0
    try std.testing.expectEqual(nz64, ev.eval(47, nz64, 0)); // cbrt(-0)=-0
    try std.testing.expectEqual(0x7FF0_0000_0000_0000, ev.eval(46, 0x7FF0_0000_0000_0000, 0x7FF8_0000_0000_0001)); // hypot(inf,nan)=inf
    const pz32: u64 = 0;
    const nz32: u64 = 0x8000_0000;
    try std.testing.expectEqual(pz32, ev.eval(15, pz32, 0)); // f32 sin(+0)
    try std.testing.expectEqual(nz32, ev.eval(15, nz32, 0)); // f32 sin(-0)
    try std.testing.expectEqual(0x3F80_0000, ev.eval(16, nz32, 0)); // f32 cos(-0)=1
}
