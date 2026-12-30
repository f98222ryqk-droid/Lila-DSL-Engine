// ===========================================================================
// AUTO-GENERATED from spec/render_spec.toml — DO NOT EDIT
// ===========================================================================
// The Table-Driven Synthesis Pipeline (compiler/build.rs) stamped this
// file from the feature manifest. Edit spec/render_spec.toml and rebuild
// (`cargo build`); never this file. Deterministic: the same spec bytes
// synthesize byte-identical output (scripts/render_gate.sh step 0).
//
// Every arm carries its spec line number (`// [spec/render_spec.toml:N]`)
// — a compile error here points at the spec entry in seconds (R2).
//
// The pipeline's 6 artifacts (R1 — all committed, no OUT_DIR):
//   compiler/src/gen_spec_registry.rs            the Rust registry (kinds/wire/limits)
//   compiler/src/gen_opcodes.rs                  the VM opcode vocabulary (consts/sig/mnemonics)
//   compiler/src/gen_spec_gates.rs               the Rust differential gates
//   runtime/src/gen_spec_registry.zig            the Zig registry + Kind/OP cross-pins
//   runtime/src/gen_gates.zig                    the Zig gate harness
//   runtime/src/gen_host_abi.zig                 the host ABI registry + export pins
//
// SPEC_HASH 0x99bcb084393ba0e5 — FNV-1a over the spec's canonical form; the SAME
// constant is stamped into every artifact and cross-pinned by the gates.

const std = @import("std");
const mosaic = @import("mosaic.zig");
const drawq = @import("drawq_plane.zig");
const core = @import("core.zig"); // the interpreter-side OP_* constants (the cross-pin target)

/// FNV-1a over the spec's canonical form — the SAME constant as
/// compiler/src/gen_spec_registry.rs (gen_spec_gates.rs reads this file
/// off disk and compares; render_gate.sh step 0 greps both).
pub const SPEC_HASH: u64 = 0x99bcb084393ba0e5;
pub const SPEC_HASH_HEX: []const u8 = "99bcb084393ba0e5";

// [spec/render_spec.toml:4112] wire_version latest
pub const WIRE_VERSION_LATEST: u16 = 21;
pub const WIRE_VERSION_LEGACY_MIN: u16 = 1;
pub const WIRE_VERSION_LEGACY_MAX: u16 = 20;
pub const MATH_F64_FMA: i32 = 0; // [spec/render_spec.toml:3677]
pub const MATH_F32_MIN: i32 = 1; // [spec/render_spec.toml:3682]
pub const MATH_F32_MAX: i32 = 2; // [spec/render_spec.toml:3687]
pub const MATH_F32_ABS: i32 = 3; // [spec/render_spec.toml:3692]
pub const MATH_F32_FLOOR: i32 = 4; // [spec/render_spec.toml:3697]
pub const MATH_F32_CEIL: i32 = 5; // [spec/render_spec.toml:3702]
pub const MATH_F32_TRUNC: i32 = 6; // [spec/render_spec.toml:3707]
pub const MATH_F32_ROUND: i32 = 7; // [spec/render_spec.toml:3712]
pub const MATH_F64_MIN: i32 = 8; // [spec/render_spec.toml:3717]
pub const MATH_F64_MAX: i32 = 9; // [spec/render_spec.toml:3722]
pub const MATH_F64_ABS: i32 = 10; // [spec/render_spec.toml:3727]
pub const MATH_F64_FLOOR: i32 = 11; // [spec/render_spec.toml:3732]
pub const MATH_F64_CEIL: i32 = 12; // [spec/render_spec.toml:3737]
pub const MATH_F64_TRUNC: i32 = 13; // [spec/render_spec.toml:3742]
pub const MATH_F64_ROUND: i32 = 14; // [spec/render_spec.toml:3747]
pub const MATH_F32_SIN: i32 = 15; // [spec/render_spec.toml:3752]
pub const MATH_F32_COS: i32 = 16; // [spec/render_spec.toml:3757]
pub const MATH_F32_TAN: i32 = 17; // [spec/render_spec.toml:3762]
pub const MATH_F32_ASIN: i32 = 18; // [spec/render_spec.toml:3767]
pub const MATH_F32_ACOS: i32 = 19; // [spec/render_spec.toml:3772]
pub const MATH_F32_ATAN2: i32 = 20; // [spec/render_spec.toml:3777]
pub const MATH_F32_EXP: i32 = 21; // [spec/render_spec.toml:3782]
pub const MATH_F32_EXP2: i32 = 22; // [spec/render_spec.toml:3787]
pub const MATH_F32_LOG: i32 = 23; // [spec/render_spec.toml:3792]
pub const MATH_F32_LOG2: i32 = 24; // [spec/render_spec.toml:3797]
pub const MATH_F32_POW: i32 = 25; // [spec/render_spec.toml:3802]
pub const MATH_F32_SINH: i32 = 26; // [spec/render_spec.toml:3807]
pub const MATH_F32_COSH: i32 = 27; // [spec/render_spec.toml:3812]
pub const MATH_F32_TANH: i32 = 28; // [spec/render_spec.toml:3817]
pub const MATH_F32_HYPOT: i32 = 29; // [spec/render_spec.toml:3822]
pub const MATH_F32_CBRT: i32 = 30; // [spec/render_spec.toml:3827]
pub const MATH_F32_FMOD: i32 = 31; // [spec/render_spec.toml:3832]
pub const MATH_F64_SIN: i32 = 32; // [spec/render_spec.toml:3837]
pub const MATH_F64_COS: i32 = 33; // [spec/render_spec.toml:3842]
pub const MATH_F64_TAN: i32 = 34; // [spec/render_spec.toml:3847]
pub const MATH_F64_ASIN: i32 = 35; // [spec/render_spec.toml:3852]
pub const MATH_F64_ACOS: i32 = 36; // [spec/render_spec.toml:3857]
pub const MATH_F64_ATAN2: i32 = 37; // [spec/render_spec.toml:3862]
pub const MATH_F64_EXP: i32 = 38; // [spec/render_spec.toml:3867]
pub const MATH_F64_EXP2: i32 = 39; // [spec/render_spec.toml:3872]
pub const MATH_F64_LOG: i32 = 40; // [spec/render_spec.toml:3877]
pub const MATH_F64_LOG2: i32 = 41; // [spec/render_spec.toml:3882]
pub const MATH_F64_POW: i32 = 42; // [spec/render_spec.toml:3887]
pub const MATH_F64_SINH: i32 = 43; // [spec/render_spec.toml:3892]
pub const MATH_F64_COSH: i32 = 44; // [spec/render_spec.toml:3897]
pub const MATH_F64_TANH: i32 = 45; // [spec/render_spec.toml:3902]
pub const MATH_F64_HYPOT: i32 = 46; // [spec/render_spec.toml:3907]
pub const MATH_F64_CBRT: i32 = 47; // [spec/render_spec.toml:3912]
pub const MATH_F64_FMOD: i32 = 48; // [spec/render_spec.toml:3917]
pub const MATH_EXT_MAX_SUB: i32 = 48;

pub const MathExtSpec = struct { name: []const u8, sub: i32, arity: i32, spec_line: u32 };
pub const MATH_EXT_SUBS = [_]MathExtSpec{
    .{ .name = "f64_fma", .sub = 0, .arity = 3, .spec_line = 3677 }, // [spec/render_spec.toml:3677]
    .{ .name = "f32_min", .sub = 1, .arity = 2, .spec_line = 3682 }, // [spec/render_spec.toml:3682]
    .{ .name = "f32_max", .sub = 2, .arity = 2, .spec_line = 3687 }, // [spec/render_spec.toml:3687]
    .{ .name = "f32_abs", .sub = 3, .arity = 1, .spec_line = 3692 }, // [spec/render_spec.toml:3692]
    .{ .name = "f32_floor", .sub = 4, .arity = 1, .spec_line = 3697 }, // [spec/render_spec.toml:3697]
    .{ .name = "f32_ceil", .sub = 5, .arity = 1, .spec_line = 3702 }, // [spec/render_spec.toml:3702]
    .{ .name = "f32_trunc", .sub = 6, .arity = 1, .spec_line = 3707 }, // [spec/render_spec.toml:3707]
    .{ .name = "f32_round", .sub = 7, .arity = 1, .spec_line = 3712 }, // [spec/render_spec.toml:3712]
    .{ .name = "f64_min", .sub = 8, .arity = 2, .spec_line = 3717 }, // [spec/render_spec.toml:3717]
    .{ .name = "f64_max", .sub = 9, .arity = 2, .spec_line = 3722 }, // [spec/render_spec.toml:3722]
    .{ .name = "f64_abs", .sub = 10, .arity = 1, .spec_line = 3727 }, // [spec/render_spec.toml:3727]
    .{ .name = "f64_floor", .sub = 11, .arity = 1, .spec_line = 3732 }, // [spec/render_spec.toml:3732]
    .{ .name = "f64_ceil", .sub = 12, .arity = 1, .spec_line = 3737 }, // [spec/render_spec.toml:3737]
    .{ .name = "f64_trunc", .sub = 13, .arity = 1, .spec_line = 3742 }, // [spec/render_spec.toml:3742]
    .{ .name = "f64_round", .sub = 14, .arity = 1, .spec_line = 3747 }, // [spec/render_spec.toml:3747]
    .{ .name = "f32_sin", .sub = 15, .arity = 1, .spec_line = 3752 }, // [spec/render_spec.toml:3752]
    .{ .name = "f32_cos", .sub = 16, .arity = 1, .spec_line = 3757 }, // [spec/render_spec.toml:3757]
    .{ .name = "f32_tan", .sub = 17, .arity = 1, .spec_line = 3762 }, // [spec/render_spec.toml:3762]
    .{ .name = "f32_asin", .sub = 18, .arity = 1, .spec_line = 3767 }, // [spec/render_spec.toml:3767]
    .{ .name = "f32_acos", .sub = 19, .arity = 1, .spec_line = 3772 }, // [spec/render_spec.toml:3772]
    .{ .name = "f32_atan2", .sub = 20, .arity = 2, .spec_line = 3777 }, // [spec/render_spec.toml:3777]
    .{ .name = "f32_exp", .sub = 21, .arity = 1, .spec_line = 3782 }, // [spec/render_spec.toml:3782]
    .{ .name = "f32_exp2", .sub = 22, .arity = 1, .spec_line = 3787 }, // [spec/render_spec.toml:3787]
    .{ .name = "f32_log", .sub = 23, .arity = 1, .spec_line = 3792 }, // [spec/render_spec.toml:3792]
    .{ .name = "f32_log2", .sub = 24, .arity = 1, .spec_line = 3797 }, // [spec/render_spec.toml:3797]
    .{ .name = "f32_pow", .sub = 25, .arity = 2, .spec_line = 3802 }, // [spec/render_spec.toml:3802]
    .{ .name = "f32_sinh", .sub = 26, .arity = 1, .spec_line = 3807 }, // [spec/render_spec.toml:3807]
    .{ .name = "f32_cosh", .sub = 27, .arity = 1, .spec_line = 3812 }, // [spec/render_spec.toml:3812]
    .{ .name = "f32_tanh", .sub = 28, .arity = 1, .spec_line = 3817 }, // [spec/render_spec.toml:3817]
    .{ .name = "f32_hypot", .sub = 29, .arity = 2, .spec_line = 3822 }, // [spec/render_spec.toml:3822]
    .{ .name = "f32_cbrt", .sub = 30, .arity = 1, .spec_line = 3827 }, // [spec/render_spec.toml:3827]
    .{ .name = "f32_fmod", .sub = 31, .arity = 2, .spec_line = 3832 }, // [spec/render_spec.toml:3832]
    .{ .name = "f64_sin", .sub = 32, .arity = 1, .spec_line = 3837 }, // [spec/render_spec.toml:3837]
    .{ .name = "f64_cos", .sub = 33, .arity = 1, .spec_line = 3842 }, // [spec/render_spec.toml:3842]
    .{ .name = "f64_tan", .sub = 34, .arity = 1, .spec_line = 3847 }, // [spec/render_spec.toml:3847]
    .{ .name = "f64_asin", .sub = 35, .arity = 1, .spec_line = 3852 }, // [spec/render_spec.toml:3852]
    .{ .name = "f64_acos", .sub = 36, .arity = 1, .spec_line = 3857 }, // [spec/render_spec.toml:3857]
    .{ .name = "f64_atan2", .sub = 37, .arity = 2, .spec_line = 3862 }, // [spec/render_spec.toml:3862]
    .{ .name = "f64_exp", .sub = 38, .arity = 1, .spec_line = 3867 }, // [spec/render_spec.toml:3867]
    .{ .name = "f64_exp2", .sub = 39, .arity = 1, .spec_line = 3872 }, // [spec/render_spec.toml:3872]
    .{ .name = "f64_log", .sub = 40, .arity = 1, .spec_line = 3877 }, // [spec/render_spec.toml:3877]
    .{ .name = "f64_log2", .sub = 41, .arity = 1, .spec_line = 3882 }, // [spec/render_spec.toml:3882]
    .{ .name = "f64_pow", .sub = 42, .arity = 2, .spec_line = 3887 }, // [spec/render_spec.toml:3887]
    .{ .name = "f64_sinh", .sub = 43, .arity = 1, .spec_line = 3892 }, // [spec/render_spec.toml:3892]
    .{ .name = "f64_cosh", .sub = 44, .arity = 1, .spec_line = 3897 }, // [spec/render_spec.toml:3897]
    .{ .name = "f64_tanh", .sub = 45, .arity = 1, .spec_line = 3902 }, // [spec/render_spec.toml:3902]
    .{ .name = "f64_hypot", .sub = 46, .arity = 2, .spec_line = 3907 }, // [spec/render_spec.toml:3907]
    .{ .name = "f64_cbrt", .sub = 47, .arity = 1, .spec_line = 3912 }, // [spec/render_spec.toml:3912]
    .{ .name = "f64_fmod", .sub = 48, .arity = 2, .spec_line = 3917 }, // [spec/render_spec.toml:3917]
};

pub const DD_ADD: i32 = 49; // [spec/render_spec.toml:3931]
pub const DD_SUB: i32 = 50; // [spec/render_spec.toml:3936]
pub const DD_MUL: i32 = 51; // [spec/render_spec.toml:3941]
pub const DD_DIV: i32 = 52; // [spec/render_spec.toml:3946]
pub const DD_SQRT: i32 = 53; // [spec/render_spec.toml:3951]
pub const DD_NEG: i32 = 54; // [spec/render_spec.toml:3956]
pub const DD_ABS: i32 = 55; // [spec/render_spec.toml:3961]
pub const DD_CMP: i32 = 56; // [spec/render_spec.toml:3966]
pub const DD_FROM_F64: i32 = 57; // [spec/render_spec.toml:3971]
pub const DD_TO_F64: i32 = 58; // [spec/render_spec.toml:3976]
pub const DD_FROM_I64: i32 = 59; // [spec/render_spec.toml:3981]
pub const DD_TO_I64: i32 = 60; // [spec/render_spec.toml:3986]
pub const DD_FROM_F32: i32 = 61; // [spec/render_spec.toml:3991]
pub const DD_TO_F32: i32 = 62; // [spec/render_spec.toml:3996]
pub const DD_PRINT: i32 = 63; // [spec/render_spec.toml:4001]
pub const DD_MAX_SUB: i32 = 63;

pub const DDMathSpec = struct { name: []const u8, sub: i32, arity: i32, spec_line: u32 };
pub const DD_MATH_SUBS = [_]DDMathSpec{
    .{ .name = "dd_add", .sub = 49, .arity = 2, .spec_line = 3931 }, // [spec/render_spec.toml:3931]
    .{ .name = "dd_sub", .sub = 50, .arity = 2, .spec_line = 3936 }, // [spec/render_spec.toml:3936]
    .{ .name = "dd_mul", .sub = 51, .arity = 2, .spec_line = 3941 }, // [spec/render_spec.toml:3941]
    .{ .name = "dd_div", .sub = 52, .arity = 2, .spec_line = 3946 }, // [spec/render_spec.toml:3946]
    .{ .name = "dd_sqrt", .sub = 53, .arity = 1, .spec_line = 3951 }, // [spec/render_spec.toml:3951]
    .{ .name = "dd_neg", .sub = 54, .arity = 1, .spec_line = 3956 }, // [spec/render_spec.toml:3956]
    .{ .name = "dd_abs", .sub = 55, .arity = 1, .spec_line = 3961 }, // [spec/render_spec.toml:3961]
    .{ .name = "dd_cmp", .sub = 56, .arity = 2, .spec_line = 3966 }, // [spec/render_spec.toml:3966]
    .{ .name = "dd_from_f64", .sub = 57, .arity = 1, .spec_line = 3971 }, // [spec/render_spec.toml:3971]
    .{ .name = "dd_to_f64", .sub = 58, .arity = 1, .spec_line = 3976 }, // [spec/render_spec.toml:3976]
    .{ .name = "dd_from_i64", .sub = 59, .arity = 1, .spec_line = 3981 }, // [spec/render_spec.toml:3981]
    .{ .name = "dd_to_i64", .sub = 60, .arity = 1, .spec_line = 3986 }, // [spec/render_spec.toml:3986]
    .{ .name = "dd_from_f32", .sub = 61, .arity = 1, .spec_line = 3991 }, // [spec/render_spec.toml:3991]
    .{ .name = "dd_to_f32", .sub = 62, .arity = 1, .spec_line = 3996 }, // [spec/render_spec.toml:3996]
    .{ .name = "dd_print", .sub = 63, .arity = 1, .spec_line = 4001 }, // [spec/render_spec.toml:4001]
};

pub const Q32_ADD: i32 = 64; // [spec/render_spec.toml:4014]
pub const Q32_SUB: i32 = 65; // [spec/render_spec.toml:4019]
pub const Q32_MUL: i32 = 66; // [spec/render_spec.toml:4024]
pub const Q32_DIV: i32 = 67; // [spec/render_spec.toml:4029]
pub const Q32_SQRT: i32 = 68; // [spec/render_spec.toml:4034]
pub const Q32_EQ: i32 = 69; // [spec/render_spec.toml:4039]
pub const Q32_NE: i32 = 70; // [spec/render_spec.toml:4044]
pub const Q32_LT: i32 = 71; // [spec/render_spec.toml:4049]
pub const Q32_GT: i32 = 72; // [spec/render_spec.toml:4054]
pub const Q32_LE: i32 = 73; // [spec/render_spec.toml:4059]
pub const Q32_GE: i32 = 74; // [spec/render_spec.toml:4064]
pub const Q32_MAX_SUB: i32 = 74;

pub const Q32MathSpec = struct { name: []const u8, sub: i32, arity: i32, spec_line: u32 };
pub const Q32_MATH_SUBS = [_]Q32MathSpec{
    .{ .name = "q32_add", .sub = 64, .arity = 2, .spec_line = 4014 }, // [spec/render_spec.toml:4014]
    .{ .name = "q32_sub", .sub = 65, .arity = 2, .spec_line = 4019 }, // [spec/render_spec.toml:4019]
    .{ .name = "q32_mul", .sub = 66, .arity = 2, .spec_line = 4024 }, // [spec/render_spec.toml:4024]
    .{ .name = "q32_div", .sub = 67, .arity = 2, .spec_line = 4029 }, // [spec/render_spec.toml:4029]
    .{ .name = "q32_sqrt", .sub = 68, .arity = 1, .spec_line = 4034 }, // [spec/render_spec.toml:4034]
    .{ .name = "q32_eq", .sub = 69, .arity = 2, .spec_line = 4039 }, // [spec/render_spec.toml:4039]
    .{ .name = "q32_ne", .sub = 70, .arity = 2, .spec_line = 4044 }, // [spec/render_spec.toml:4044]
    .{ .name = "q32_lt", .sub = 71, .arity = 2, .spec_line = 4049 }, // [spec/render_spec.toml:4049]
    .{ .name = "q32_gt", .sub = 72, .arity = 2, .spec_line = 4054 }, // [spec/render_spec.toml:4054]
    .{ .name = "q32_le", .sub = 73, .arity = 2, .spec_line = 4059 }, // [spec/render_spec.toml:4059]
    .{ .name = "q32_ge", .sub = 74, .arity = 2, .spec_line = 4064 }, // [spec/render_spec.toml:4064]
};

pub const CONV_Q32_FROM_I64: i32 = 75; // [spec/render_spec.toml:4074]
pub const CONV_Q32_TO_I64: i32 = 76; // [spec/render_spec.toml:4079]
pub const CONV_Q32_FROM_F64: i32 = 77; // [spec/render_spec.toml:4084]
pub const CONV_Q32_TO_F64: i32 = 78; // [spec/render_spec.toml:4089]
pub const CONV_Q32_FROM_FIXED: i32 = 79; // [spec/render_spec.toml:4094]
pub const CONV_Q32_TO_FIXED: i32 = 80; // [spec/render_spec.toml:4099]
pub const CONV_MAX_SUB: i32 = 80;

pub const ConvMathSpec = struct { name: []const u8, sub: i32, arity: i32, spec_line: u32 };
pub const CONV_MATH_SUBS = [_]ConvMathSpec{
    .{ .name = "conv_q32_from_i64", .sub = 75, .arity = 1, .spec_line = 4074 }, // [spec/render_spec.toml:4074]
    .{ .name = "conv_q32_to_i64", .sub = 76, .arity = 1, .spec_line = 4079 }, // [spec/render_spec.toml:4079]
    .{ .name = "conv_q32_from_f64", .sub = 77, .arity = 1, .spec_line = 4084 }, // [spec/render_spec.toml:4084]
    .{ .name = "conv_q32_to_f64", .sub = 78, .arity = 1, .spec_line = 4089 }, // [spec/render_spec.toml:4089]
    .{ .name = "conv_q32_from_fixed", .sub = 79, .arity = 1, .spec_line = 4094 }, // [spec/render_spec.toml:4094]
    .{ .name = "conv_q32_to_fixed", .sub = 80, .arity = 1, .spec_line = 4099 }, // [spec/render_spec.toml:4099]
};

pub const TokenSemantics = enum {
    // `ignored` — first used by [spec/render_spec.toml:1934] sphere
    ignored,
    // `half_length_q8` — first used by [spec/render_spec.toml:1954] capsule
    half_length_q8,
};

pub const BinStrategy = enum {
    // `exact_conic` — [spec/render_spec.toml:1934] sphere
    exact_conic,
    // `sphere_exact` — [spec/render_spec.toml:1944] glow
    sphere_exact,
    // `capsule_union` — [spec/render_spec.toml:1954] capsule
    capsule_union,
    // `box_hull` — [spec/render_spec.toml:1964] box
    box_hull,
    // `screen_rect` — [spec/render_spec.toml:1994] glyph
    screen_rect,
};

/// One primitive's registry row — routing only (R4: the math is
/// handwritten in mosaic.zig at `zig_solver`)
pub const PrimSpec = struct {
    name: []const u8,
    /// the ABI-8 wire byte — cross-pinned against mosaic.Kind below
    wire: u8,
    /// the mosaic.zig Kind member name (the cross-pin target)
    zig_kind: []const u8,
    zig_solver: []const u8,
    wgsl_solver: []const u8,
    bin: BinStrategy,
    token: TokenSemantics,
    /// false for a mesh archetype (the meshlet path, no analytic solve)
    analytic: bool,
    spec_line: u32,
};

/// the primitive vocabulary, in spec order (7 primitives)
pub const prims = [7]PrimSpec{
    // [spec/render_spec.toml:1934] primitive sphere (wire 0)
    // the ellipsoid kind under the a == b == c archetype contract
    .{ .name = "sphere", .wire = 0, .zig_kind = "ellipsoid", .zig_solver = "mosaic.solveQuad", .wgsl_solver = "solve_quad", .bin = .exact_conic, .token = .ignored, .analytic = true, .spec_line = 1934 },
    // [spec/render_spec.toml:1944] primitive glow (wire 7)
    // the emission field — deliberately unoccluded (starfield doctrine)
    .{ .name = "glow", .wire = 7, .zig_kind = "glow", .zig_solver = "mosaic.renderTileCore", .wgsl_solver = "glow_sums", .bin = .sphere_exact, .token = .ignored, .analytic = true, .spec_line = 1944 },
    // [spec/render_spec.toml:1954] primitive capsule (wire 8)
    // the spherocylinder — characters/lasers (wave 2)
    .{ .name = "capsule", .wire = 8, .zig_kind = "capsule", .zig_solver = "mosaic.capsuleTraceVec", .wgsl_solver = "capsule_union", .bin = .capsule_union, .token = .half_length_q8, .analytic = true, .spec_line = 1954 },
    // [spec/render_spec.toml:1964] primitive box (wire 5)
    // the oriented architectural primitive — walls/floors (wave 2)
    .{ .name = "box", .wire = 5, .zig_kind = "box", .zig_solver = "mosaic.boxTraceVec", .wgsl_solver = "box_slabs", .bin = .box_hull, .token = .ignored, .analytic = true, .spec_line = 1964 },
    // [spec/render_spec.toml:1974] primitive cylinder (wire 1)
    // the analytic cylinder under the r == a == b archetype contract
    .{ .name = "cylinder", .wire = 1, .zig_kind = "cylinder", .zig_solver = "mosaic.tracePrim", .wgsl_solver = "cylinder_quad", .bin = .exact_conic, .token = .ignored, .analytic = true, .spec_line = 1974 },
    // [spec/render_spec.toml:1994] primitive glyph (wire 10)
    // a screen-space 5x7 glyph cell drawn by the modern plane's text arm
    .{ .name = "glyph", .wire = 10, .zig_kind = "text", .zig_solver = "mqArmText", .wgsl_solver = "text_cell", .bin = .screen_rect, .token = .ignored, .analytic = false, .spec_line = 1994 },
    // [spec/render_spec.toml:2005] primitive mesh (wire 9)
    // a mesh archetype drawn through the meshlet path (no analytic solve)
    .{ .name = "mesh", .wire = 9, .zig_kind = "mesh", .zig_solver = "render3d.draw3d", .wgsl_solver = "mesh_surface", .bin = .box_hull, .token = .ignored, .analytic = false, .spec_line = 2005 },
};

/// the drawq row's packed size (spec/render_spec.toml:2022)
pub const DRAWQ_ROW_BYTES: u32 = 64;
/// the row alignment: every row starts on this boundary
pub const DRAWQ_ROW_ALIGN: u32 = 64;
/// the .libyte version that carries the 64 B row (older carts keep 24 B)
pub const DRAWQ_ROW_WIRE_VER: u8 = 19;
pub const DrawqKindSpec = struct { name: []const u8, id: u8, prim: []const u8, spec_line: u32 };

/// the six row kinds, in spec order (9 kinds)
pub const drawq_kinds = [9]DrawqKindSpec{
    // [spec/render_spec.toml:2035] drawq_kind sphere
    .{ .name = "sphere", .id = 0, .prim = "sphere", .spec_line = 2035 },
    // [spec/render_spec.toml:2041] drawq_kind glow
    .{ .name = "glow", .id = 1, .prim = "glow", .spec_line = 2041 },
    // [spec/render_spec.toml:2047] drawq_kind box
    .{ .name = "box", .id = 2, .prim = "box", .spec_line = 2047 },
    // [spec/render_spec.toml:2053] drawq_kind cylinder
    .{ .name = "cylinder", .id = 3, .prim = "cylinder", .spec_line = 2053 },
    // [spec/render_spec.toml:2059] drawq_kind capsule
    .{ .name = "capsule", .id = 4, .prim = "capsule", .spec_line = 2059 },
    // [spec/render_spec.toml:2065] drawq_kind mesh
    .{ .name = "mesh", .id = 5, .prim = "mesh", .spec_line = 2065 },
    // [spec/render_spec.toml:2071] drawq_kind glyph
    .{ .name = "glyph", .id = 6, .prim = "glyph", .spec_line = 2071 },
    // [spec/render_spec.toml:2077] drawq_kind terrain
    .{ .name = "terrain", .id = 7, .prim = "mesh", .spec_line = 2077 },
    // [spec/render_spec.toml:2083] drawq_kind light
    .{ .name = "light", .id = 8, .prim = "mesh", .spec_line = 2083 },
};

/// look up a row kind's wire id by name
pub fn drawqKindId(n: []const u8) ?u8 {
    for (drawq_kinds) |k| { if (std.mem.eql(u8, k.name, n)) return k.id; }
    return null;
}

/// the mosaic Kind a row kind routes to (null for mesh)
pub fn drawqKindPrim(id: u8) ?[]const u8 {
    for (drawq_kinds) |k| { if (k.id == id) return k.prim; }
    return null;
}

/// one IR type spelling: generated name, the .lila spelling, the storage width
pub const IrTypeSpec = struct { name: []const u8, lila: []const u8, storage: []const u8, spec_line: u32 };

/// every declared IR type spelling, in spec order (2 types)
pub const ir_types = [2]IrTypeSpec{
    // [spec/render_spec.toml:2097] ir_type sector_f32
    .{ .name = "sector_f32", .lila = "sector_f32", .storage = "f32", .spec_line = 2097 },
    // [spec/render_spec.toml:2103] ir_type rotor32
    .{ .name = "rotor32", .lila = "rotor", .storage = "f32x4", .spec_line = 2103 },
};

/// the front-end's f32 position spelling (spec/render_spec.toml:2097)
pub const sector_f32_spelling = "sector_f32";
/// the scalar width behind that spelling
pub const sector_f32_storage = "f32";

/// [spec/render_spec.toml:2114] meshlet_row m10 — EXACTLY 10 bytes
pub const meshlet_row_bytes: usize = 10;
pub const meshlet_row_align: usize = 1;
pub const meshlet_row_fields = [_][]const u8{ "id u16", "vert_first u16", "vert_count u8", "tri_count u8", "center q2 i8[3]", "radius q2 u8" };

/// [spec/render_spec.toml:2150] octahedral normal16 — the 2 B normal codec
pub const octahedral_normal_bytes: usize = 2;
pub const octahedral_max_microdeg: u64 = 776000;

/// [spec/render_spec.toml:2132] sat_table sat32 — one summed-area cell
pub const sat_cell_bytes: usize = 4;

/// one [[fast_math]] row: variant, fixed step count, error bound (ppb)
pub const FastMathSpec = struct { name: []const u8, steps: u32, max_rel_err_ppb: u64, spec_line: u32 };

pub const fast_math = [2]FastMathSpec{
    // [spec/render_spec.toml:2138] fast_math rsqrt_cheap
    .{ .name = "rsqrt_cheap", .steps = 2, .max_rel_err_ppb = 5000, .spec_line = 2138 },
    // [spec/render_spec.toml:2144] fast_math rsqrt_refined
    .{ .name = "rsqrt_refined", .steps = 3, .max_rel_err_ppb = 200, .spec_line = 2144 },
};

/// the bound for a named variant (null: not declared)
pub fn fastMathBoundPpb(n: []const u8) ?u64 {
    for (fast_math) |f| { if (std.mem.eql(u8, f.name, n)) return f.max_rel_err_ppb; }
    return null;
}

/// [spec/render_spec.toml:2126] epilogue hdrp_single_pass — exposure,tonemap,grade,dither,transfer
pub const epilogue_order: []const u8 = "exposure,tonemap,grade,dither,transfer";
pub const epilogue_default_on: bool = false;

comptime {
    // the 64 B row IS the runtime struct: size, alignment and kind offset
    if (@sizeOf(drawq.Row64) != DRAWQ_ROW_BYTES)
        @compileError("drawq.Row64 drifted from the spec's drawq_row bytes");
    if (@sizeOf(drawq.Row64) % DRAWQ_ROW_ALIGN != 0)
        @compileError("drawq.Row64's size is not a multiple of the spec's drawq_row align");
    if (@offsetOf(drawq.Row64, "kind") != 22)
        @compileError("drawq.Row64.kind drifted from offset 22");
    for (drawq_kinds, 0..) |a, i| {
        if (a.id >= 64) @compileError("drawq kind id must leave 63..255 free");
        for (drawq_kinds[i + 1 ..]) |b| if (a.id == b.id)
            @compileError("spec/render_spec.toml: duplicate drawq kind id");
    }
}

/// look up by wire byte (the drawq plane's slotKind consumer)
pub fn byWire(w: u8) ?*const PrimSpec {
    for (&prims) |*p| {
        if (p.wire == w) return p;
    }
    return null;
}

/// look up by DSL name
pub fn byName(n: []const u8) ?*const PrimSpec {
    for (&prims) |*p| {
        if (std.mem.eql(u8, p.name, n)) return p;
    }
    return null;
}

/// One style node's routing row (the kernel math is render_emit.rs — R4)
pub const StyleNodeSpec = struct {
    name: []const u8,
    dsl_field: []const u8,
    kernel: bool,
    spec_line: u32,
};

/// the style node set, in spec order (5 nodes)
pub const style_nodes = [5]StyleNodeSpec{
    // [spec/render_spec.toml:2172] style_node light
    // flat = no shaping; cel = the multi-band toon step (thresholds squared-form, sign-guarded)
    .{ .name = "light", .dsl_field = "light", .kernel = true, .spec_line = 2172 },
    // [spec/render_spec.toml:2185] style_node sun
    // the integer direction, f64-normalized, rounded once at emission (S7)
    .{ .name = "sun", .dsl_field = "sun", .kernel = true, .spec_line = 2185 },
    // [spec/render_spec.toml:2194] style_node ramp
    // the piecewise-linear curve baked to three per-channel LUTs (S8)
    .{ .name = "ramp", .dsl_field = "ramp", .kernel = true, .spec_line = 2194 },
    // [spec/render_spec.toml:2200] style_node fog
    // the depth blend — surface law, the no-winner branch stays unfogged
    .{ .name = "fog", .dsl_field = "fog", .kernel = true, .spec_line = 2200 },
    // [spec/render_spec.toml:2210] style_node quantize
    // the output posterize — gr..gb only, alpha is coverage (never quantized)
    .{ .name = "quantize", .dsl_field = "quantize", .kernel = true, .spec_line = 2210 },
};

pub const OpcodeSpec = struct {
    name: []const u8,
    code: u16,
    /// the AOT posture: "all" | "c" | "llvm" | "bridge"
    tier: []const u8,
    /// a reserved slot (never emitted, no core.zig OP_* const)
    reserved: bool,
    wire_min_ver: u32,
    spec_line: u32,
};

/// the opcode set, in spec order (279 opcodes — v81: the full table)
pub const opcodes = [279]OpcodeSpec{
    // [spec/render_spec.toml:75] opcode MESH_TILE (0x0000)
    .{ .name = "MESH_TILE", .code = 0, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 75 },
    // [spec/render_spec.toml:81] opcode PUSH_S8 (0x0001)
    .{ .name = "PUSH_S8", .code = 1, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 81 },
    // [spec/render_spec.toml:87] opcode PUSH_POOL (0x0002)
    .{ .name = "PUSH_POOL", .code = 2, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 87 },
    // [spec/render_spec.toml:93] opcode LD_LOCAL (0x0003)
    .{ .name = "LD_LOCAL", .code = 3, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 93 },
    // [spec/render_spec.toml:100] opcode ST_LOCAL (0x0004)
    .{ .name = "ST_LOCAL", .code = 4, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 100 },
    // [spec/render_spec.toml:107] opcode LD_GLBL (0x0005)
    .{ .name = "LD_GLBL", .code = 5, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 107 },
    // [spec/render_spec.toml:114] opcode ST_GLBL (0x0006)
    .{ .name = "ST_GLBL", .code = 6, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 114 },
    // [spec/render_spec.toml:121] opcode LD_ENT (0x0007)
    .{ .name = "LD_ENT", .code = 7, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 121 },
    // [spec/render_spec.toml:128] opcode ST_ENT (0x0008)
    .{ .name = "ST_ENT", .code = 8, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 128 },
    // [spec/render_spec.toml:135] opcode ADD_F (0x0009)
    .{ .name = "ADD_F", .code = 9, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 135 },
    // [spec/render_spec.toml:141] opcode SUB_F (0x000A)
    .{ .name = "SUB_F", .code = 10, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 141 },
    // [spec/render_spec.toml:147] opcode MUL_F (0x000B)
    .{ .name = "MUL_F", .code = 11, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 147 },
    // [spec/render_spec.toml:153] opcode DIV_F (0x000C)
    .{ .name = "DIV_F", .code = 12, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 153 },
    // [spec/render_spec.toml:159] opcode ADD_I (0x000D)
    .{ .name = "ADD_I", .code = 13, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 159 },
    // [spec/render_spec.toml:165] opcode SUB_I (0x000E)
    .{ .name = "SUB_I", .code = 14, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 165 },
    // [spec/render_spec.toml:171] opcode MUL_I (0x000F)
    .{ .name = "MUL_I", .code = 15, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 171 },
    // [spec/render_spec.toml:177] opcode DIV_I (0x0010)
    .{ .name = "DIV_I", .code = 16, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 177 },
    // [spec/render_spec.toml:183] opcode MOD_I (0x0011)
    .{ .name = "MOD_I", .code = 17, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 183 },
    // [spec/render_spec.toml:189] opcode AND_I (0x0012)
    .{ .name = "AND_I", .code = 18, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 189 },
    // [spec/render_spec.toml:195] opcode OR_I (0x0013)
    .{ .name = "OR_I", .code = 19, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 195 },
    // [spec/render_spec.toml:201] opcode XOR_I (0x0014)
    .{ .name = "XOR_I", .code = 20, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 201 },
    // [spec/render_spec.toml:207] opcode SHL (0x0015)
    .{ .name = "SHL", .code = 21, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 207 },
    // [spec/render_spec.toml:213] opcode SHR (0x0016)
    .{ .name = "SHR", .code = 22, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 213 },
    // [spec/render_spec.toml:219] opcode AND_B (0x0017)
    .{ .name = "AND_B", .code = 23, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 219 },
    // [spec/render_spec.toml:225] opcode OR_B (0x0018)
    .{ .name = "OR_B", .code = 24, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 225 },
    // [spec/render_spec.toml:231] opcode NOT_B (0x0019)
    .{ .name = "NOT_B", .code = 25, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 231 },
    // [spec/render_spec.toml:237] opcode NEG (0x001A)
    .{ .name = "NEG", .code = 26, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 237 },
    // [spec/render_spec.toml:243] opcode EQ_F (0x001B)
    .{ .name = "EQ_F", .code = 27, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 243 },
    // [spec/render_spec.toml:249] opcode NE_F (0x001C)
    .{ .name = "NE_F", .code = 28, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 249 },
    // [spec/render_spec.toml:255] opcode LT_F (0x001D)
    .{ .name = "LT_F", .code = 29, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 255 },
    // [spec/render_spec.toml:261] opcode GT_F (0x001E)
    .{ .name = "GT_F", .code = 30, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 261 },
    // [spec/render_spec.toml:267] opcode LE_F (0x001F)
    .{ .name = "LE_F", .code = 31, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 267 },
    // [spec/render_spec.toml:273] opcode GE_F (0x0020)
    .{ .name = "GE_F", .code = 32, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 273 },
    // [spec/render_spec.toml:279] opcode EQ_I (0x0021)
    .{ .name = "EQ_I", .code = 33, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 279 },
    // [spec/render_spec.toml:285] opcode NE_I (0x0022)
    .{ .name = "NE_I", .code = 34, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 285 },
    // [spec/render_spec.toml:291] opcode LT_I (0x0023)
    .{ .name = "LT_I", .code = 35, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 291 },
    // [spec/render_spec.toml:297] opcode GT_I (0x0024)
    .{ .name = "GT_I", .code = 36, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 297 },
    // [spec/render_spec.toml:303] opcode LE_I (0x0025)
    .{ .name = "LE_I", .code = 37, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 303 },
    // [spec/render_spec.toml:309] opcode GE_I (0x0026)
    .{ .name = "GE_I", .code = 38, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 309 },
    // [spec/render_spec.toml:315] opcode SIN (0x0027)
    .{ .name = "SIN", .code = 39, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 315 },
    // [spec/render_spec.toml:321] opcode COS (0x0028)
    .{ .name = "COS", .code = 40, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 321 },
    // [spec/render_spec.toml:327] opcode RAND_MAX (0x0029)
    .{ .name = "RAND_MAX", .code = 41, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 327 },
    // [spec/render_spec.toml:333] opcode ANIM (0x002A)
    .{ .name = "ANIM", .code = 42, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 333 },
    // [spec/render_spec.toml:339] opcode KEY (0x002B)
    .{ .name = "KEY", .code = 43, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 339 },
    // [spec/render_spec.toml:345] opcode JMP (0x002C)
    .{ .name = "JMP", .code = 44, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 345 },
    // [spec/render_spec.toml:351] opcode JZ (0x002D)
    .{ .name = "JZ", .code = 45, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 351 },
    // [spec/render_spec.toml:357] opcode JNZ (0x002E)
    .{ .name = "JNZ", .code = 46, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 357 },
    // [spec/render_spec.toml:363] opcode FOR_BGN (0x002F)
    .{ .name = "FOR_BGN", .code = 47, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 363 },
    // [spec/render_spec.toml:369] opcode FOR_ADV (0x0030)
    .{ .name = "FOR_ADV", .code = 48, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 369 },
    // [spec/render_spec.toml:375] opcode SPAWN (0x0031)
    .{ .name = "SPAWN", .code = 49, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 375 },
    // [spec/render_spec.toml:381] opcode KILL (0x0032)
    .{ .name = "KILL", .code = 50, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 381 },
    // [spec/render_spec.toml:387] opcode SFX (0x0033)
    .{ .name = "SFX", .code = 51, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 387 },
    // [spec/render_spec.toml:393] opcode MUSIC (0x0034)
    .{ .name = "MUSIC", .code = 52, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 393 },
    // [spec/render_spec.toml:399] opcode STOP_MUSIC (0x0035)
    .{ .name = "STOP_MUSIC", .code = 53, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 399 },
    // [spec/render_spec.toml:405] opcode GOTO (0x0036)
    .{ .name = "GOTO", .code = 54, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 405 },
    // [spec/render_spec.toml:411] opcode DRAW (0x0037)
    .{ .name = "DRAW", .code = 55, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 411 },
    // [spec/render_spec.toml:417] opcode DRAW_TEXT (0x0038)
    .{ .name = "DRAW_TEXT", .code = 56, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 417 },
    // [spec/render_spec.toml:423] opcode DRAW_NUM (0x0039)
    .{ .name = "DRAW_NUM", .code = 57, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 423 },
    // [spec/render_spec.toml:429] opcode CALL_TBL (0x003A)
    .{ .name = "CALL_TBL", .code = 58, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 429 },
    // [spec/render_spec.toml:435] opcode COUNT (0x003B)
    .{ .name = "COUNT", .code = 59, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 435 },
    // [spec/render_spec.toml:441] opcode RET (0x003C)
    .{ .name = "RET", .code = 60, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 441 },
    // [spec/render_spec.toml:447] opcode CALL_FN (0x003D)
    .{ .name = "CALL_FN", .code = 61, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 447 },
    // [spec/render_spec.toml:453] opcode I2F (0x003E)
    .{ .name = "I2F", .code = 62, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 453 },
    // [spec/render_spec.toml:459] opcode F2I (0x003F)
    .{ .name = "F2I", .code = 63, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 459 },
    // [spec/render_spec.toml:465] opcode SHAKE (0x0040)
    .{ .name = "SHAKE", .code = 64, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 465 },
    // [spec/render_spec.toml:471] opcode CAMERA (0x0041)
    .{ .name = "CAMERA", .code = 65, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 471 },
    // [spec/render_spec.toml:477] opcode MUSIC_VOL (0x0042)
    .{ .name = "MUSIC_VOL", .code = 66, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 477 },
    // [spec/render_spec.toml:483] opcode SAVE (0x0043)
    .{ .name = "SAVE", .code = 67, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 483 },
    // [spec/render_spec.toml:489] opcode SAVED (0x0044)
    .{ .name = "SAVED", .code = 68, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 489 },
    // [spec/render_spec.toml:495] opcode DIST (0x0045)
    .{ .name = "DIST", .code = 69, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 495 },
    // [spec/render_spec.toml:501] opcode ATAN2 (0x0046)
    .{ .name = "ATAN2", .code = 70, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 501 },
    // [spec/render_spec.toml:507] opcode CAM_X (0x0047)
    .{ .name = "CAM_X", .code = 71, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 507 },
    // [spec/render_spec.toml:513] opcode CAM_Y (0x0048)
    .{ .name = "CAM_Y", .code = 72, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 513 },
    // [spec/render_spec.toml:519] opcode SWEPT (0x0049)
    .{ .name = "SWEPT", .code = 73, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 519 },
    // [spec/render_spec.toml:525] opcode COLLIDE_MASK (0x004A)
    .{ .name = "COLLIDE_MASK", .code = 74, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 525 },
    // [spec/render_spec.toml:531] opcode FOR_MASK_BGN (0x004B)
    .{ .name = "FOR_MASK_BGN", .code = 75, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 531 },
    // [spec/render_spec.toml:537] opcode FOR_MASK_ADV (0x004C)
    .{ .name = "FOR_MASK_ADV", .code = 76, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 537 },
    // [spec/render_spec.toml:543] opcode FSM_NEXT (0x004D)
    .{ .name = "FSM_NEXT", .code = 77, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 543 },
    // [spec/render_spec.toml:549] opcode SEL (0x004E)
    .{ .name = "SEL", .code = 78, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 549 },
    // [spec/render_spec.toml:555] opcode LD_GARR (0x004F)
    .{ .name = "LD_GARR", .code = 79, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 555 },
    // [spec/render_spec.toml:561] opcode ST_GARR (0x0050)
    .{ .name = "ST_GARR", .code = 80, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 561 },
    // [spec/render_spec.toml:567] opcode LD_EARR (0x0051)
    .{ .name = "LD_EARR", .code = 81, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 567 },
    // [spec/render_spec.toml:573] opcode ST_EARR (0x0052)
    .{ .name = "ST_EARR", .code = 82, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 573 },
    // [spec/render_spec.toml:579] opcode DUP (0x0053)
    .{ .name = "DUP", .code = 83, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 579 },
    // [spec/render_spec.toml:585] opcode CAM3 (0x0054)
    .{ .name = "CAM3", .code = 84, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 585 },
    // [spec/render_spec.toml:591] opcode PROJ3 (0x0055)
    .{ .name = "PROJ3", .code = 85, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 591 },
    // [spec/render_spec.toml:597] opcode PROJ_X (0x0056)
    .{ .name = "PROJ_X", .code = 86, .tier = "llvm", .reserved = false, .wire_min_ver = 0, .spec_line = 597 },
    // [spec/render_spec.toml:603] opcode PROJ_Y (0x0057)
    .{ .name = "PROJ_Y", .code = 87, .tier = "llvm", .reserved = false, .wire_min_ver = 0, .spec_line = 603 },
    // [spec/render_spec.toml:609] opcode PROJ_OK (0x0058)
    .{ .name = "PROJ_OK", .code = 88, .tier = "llvm", .reserved = false, .wire_min_ver = 0, .spec_line = 609 },
    // [spec/render_spec.toml:615] opcode DRAW3D (0x0059)
    .{ .name = "DRAW3D", .code = 89, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 615 },
    // [spec/render_spec.toml:621] opcode QUAT_AA (0x005A)
    .{ .name = "QUAT_AA", .code = 90, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 621 },
    // [spec/render_spec.toml:627] opcode Q_MUL (0x005B)
    .{ .name = "Q_MUL", .code = 91, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 627 },
    // [spec/render_spec.toml:633] opcode M4_QT (0x005C)
    .{ .name = "M4_QT", .code = 92, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 633 },
    // [spec/render_spec.toml:639] opcode M4_MUL (0x005D)
    .{ .name = "M4_MUL", .code = 93, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 639 },
    // [spec/render_spec.toml:645] opcode SKIN3 (0x005E)
    .{ .name = "SKIN3", .code = 94, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 645 },
    // [spec/render_spec.toml:651] opcode DRAW3DI (0x005F)
    .{ .name = "DRAW3DI", .code = 95, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 651 },
    // [spec/render_spec.toml:657] opcode RET_V (0x0060)
    .{ .name = "RET_V", .code = 96, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 657 },
    // [spec/render_spec.toml:663] opcode RET_GET (0x0061)
    .{ .name = "RET_GET", .code = 97, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 663 },
    // [spec/render_spec.toml:669] opcode ITER_POP (0x0062)
    .{ .name = "ITER_POP", .code = 98, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 669 },
    // [spec/render_spec.toml:675] opcode KEY_EDGE (0x0063)
    .{ .name = "KEY_EDGE", .code = 99, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 675 },
    // [spec/render_spec.toml:681] opcode DIST_NEAR (0x0064)
    .{ .name = "DIST_NEAR", .code = 100, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 681 },
    // [spec/render_spec.toml:687] opcode M4_LOOK (0x0065)
    .{ .name = "M4_LOOK", .code = 101, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 687 },
    // [spec/render_spec.toml:693] opcode F32_ADD (0x0066)
    .{ .name = "F32_ADD", .code = 102, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 693 },
    // [spec/render_spec.toml:699] opcode F32_SUB (0x0067)
    .{ .name = "F32_SUB", .code = 103, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 699 },
    // [spec/render_spec.toml:705] opcode F32_MUL (0x0068)
    .{ .name = "F32_MUL", .code = 104, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 705 },
    // [spec/render_spec.toml:711] opcode F32_DIV (0x0069)
    .{ .name = "F32_DIV", .code = 105, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 711 },
    // [spec/render_spec.toml:717] opcode F32_SQRT (0x006A)
    .{ .name = "F32_SQRT", .code = 106, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 717 },
    // [spec/render_spec.toml:723] opcode F32_EQ (0x006B)
    .{ .name = "F32_EQ", .code = 107, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 723 },
    // [spec/render_spec.toml:729] opcode F32_NE (0x006C)
    .{ .name = "F32_NE", .code = 108, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 729 },
    // [spec/render_spec.toml:735] opcode F32_LT (0x006D)
    .{ .name = "F32_LT", .code = 109, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 735 },
    // [spec/render_spec.toml:741] opcode F32_GT (0x006E)
    .{ .name = "F32_GT", .code = 110, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 741 },
    // [spec/render_spec.toml:747] opcode F32_LE (0x006F)
    .{ .name = "F32_LE", .code = 111, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 747 },
    // [spec/render_spec.toml:753] opcode F32_GE (0x0070)
    .{ .name = "F32_GE", .code = 112, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 753 },
    // [spec/render_spec.toml:759] opcode I2F32 (0x0071)
    .{ .name = "I2F32", .code = 113, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 759 },
    // [spec/render_spec.toml:765] opcode F322I (0x0072)
    .{ .name = "F322I", .code = 114, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 765 },
    // [spec/render_spec.toml:771] opcode FIX2F32 (0x0073)
    .{ .name = "FIX2F32", .code = 115, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 771 },
    // [spec/render_spec.toml:777] opcode F322FIX (0x0074)
    .{ .name = "F322FIX", .code = 116, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 777 },
    // [spec/render_spec.toml:791] opcode FMA_F32 (0x00E6)
    .{ .name = "FMA_F32", .code = 230, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 791 },
    // [spec/render_spec.toml:804] opcode ROTOR_MUL (0x00E7)
    .{ .name = "ROTOR_MUL", .code = 231, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 804 },
    // [spec/render_spec.toml:810] opcode ROTOR_PT (0x00E8)
    .{ .name = "ROTOR_PT", .code = 232, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 810 },
    // [spec/render_spec.toml:816] opcode ROTOR_NRM (0x00E9)
    .{ .name = "ROTOR_NRM", .code = 233, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 816 },
    // [spec/render_spec.toml:822] opcode PL_PUSH (0x0076)
    .{ .name = "PL_PUSH", .code = 118, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 822 },
    // [spec/render_spec.toml:828] opcode PL_REM (0x0077)
    .{ .name = "PL_REM", .code = 119, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 828 },
    // [spec/render_spec.toml:834] opcode PL_LEN (0x0078)
    .{ .name = "PL_LEN", .code = 120, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 834 },
    // [spec/render_spec.toml:840] opcode PL_LD (0x0079)
    .{ .name = "PL_LD", .code = 121, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 840 },
    // [spec/render_spec.toml:846] opcode PL_ST (0x007A)
    .{ .name = "PL_ST", .code = 122, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 846 },
    // [spec/render_spec.toml:852] opcode PL_FOR_BGN (0x007B)
    .{ .name = "PL_FOR_BGN", .code = 123, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 852 },
    // [spec/render_spec.toml:858] opcode PL_FOR_ADV (0x007C)
    .{ .name = "PL_FOR_ADV", .code = 124, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 858 },
    // [spec/render_spec.toml:864] opcode AGG (0x007D)
    .{ .name = "AGG", .code = 125, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 864 },
    // [spec/render_spec.toml:870] opcode TEX_SET (0x007E)
    .{ .name = "TEX_SET", .code = 126, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 870 },
    // [spec/render_spec.toml:885] opcode PSORT (0x007F)
    .{ .name = "PSORT", .code = 127, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 885 },
    // [spec/render_spec.toml:891] opcode M_PUT (0x0080)
    .{ .name = "M_PUT", .code = 128, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 891 },
    // [spec/render_spec.toml:897] opcode M_GET (0x0081)
    .{ .name = "M_GET", .code = 129, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 897 },
    // [spec/render_spec.toml:903] opcode M_DEL (0x0082)
    .{ .name = "M_DEL", .code = 130, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 903 },
    // [spec/render_spec.toml:909] opcode M_LEN (0x0083)
    .{ .name = "M_LEN", .code = 131, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 909 },
    // [spec/render_spec.toml:915] opcode RAY (0x0084)
    .{ .name = "RAY", .code = 132, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 915 },
    // [spec/render_spec.toml:921] opcode RAY_X (0x0085)
    .{ .name = "RAY_X", .code = 133, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 921 },
    // [spec/render_spec.toml:927] opcode RAY_Y (0x0086)
    .{ .name = "RAY_Y", .code = 134, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 927 },
    // [spec/render_spec.toml:933] opcode ASTAR (0x0087)
    .{ .name = "ASTAR", .code = 135, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 933 },
    // [spec/render_spec.toml:939] opcode FRAME (0x0088)
    .{ .name = "FRAME", .code = 136, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 939 },
    // [spec/render_spec.toml:945] opcode DRAW_NUMZ (0x0089)
    .{ .name = "DRAW_NUMZ", .code = 137, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 945 },
    // [spec/render_spec.toml:951] opcode NOISE1 (0x008A)
    .{ .name = "NOISE1", .code = 138, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 951 },
    // [spec/render_spec.toml:957] opcode NOISE2 (0x008B)
    .{ .name = "NOISE2", .code = 139, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 957 },
    // [spec/render_spec.toml:963] opcode M_NEXT (0x008C)
    .{ .name = "M_NEXT", .code = 140, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 963 },
    // [spec/render_spec.toml:969] opcode M_NEXT_V (0x008D)
    .{ .name = "M_NEXT_V", .code = 141, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 969 },
    // [spec/render_spec.toml:975] opcode M_NEXT_C (0x008E)
    .{ .name = "M_NEXT_C", .code = 142, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 975 },
    // [spec/render_spec.toml:981] opcode QPUSH (0x008F)
    .{ .name = "QPUSH", .code = 143, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 981 },
    // [spec/render_spec.toml:987] opcode QPOP (0x0090)
    .{ .name = "QPOP", .code = 144, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 987 },
    // [spec/render_spec.toml:993] opcode QLEN (0x0091)
    .{ .name = "QLEN", .code = 145, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 993 },
    // [spec/render_spec.toml:999] opcode SPUSH (0x0092)
    .{ .name = "SPUSH", .code = 146, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 999 },
    // [spec/render_spec.toml:1005] opcode SPOP (0x0093)
    .{ .name = "SPOP", .code = 147, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1005 },
    // [spec/render_spec.toml:1011] opcode SLEN (0x0094)
    .{ .name = "SLEN", .code = 148, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1011 },
    // [spec/render_spec.toml:1017] opcode SPEEK (0x0095)
    .{ .name = "SPEEK", .code = 149, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1017 },
    // [spec/render_spec.toml:1023] opcode AFILL (0x0096)
    .{ .name = "AFILL", .code = 150, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1023 },
    // [spec/render_spec.toml:1029] opcode ACOPY (0x0097)
    .{ .name = "ACOPY", .code = 151, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1029 },
    // [spec/render_spec.toml:1035] opcode ASHUF (0x0098)
    .{ .name = "ASHUF", .code = 152, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1035 },
    // [spec/render_spec.toml:1041] opcode AFIND (0x0099)
    .{ .name = "AFIND", .code = 153, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1041 },
    // [spec/render_spec.toml:1047] opcode ACOUNT (0x009A)
    .{ .name = "ACOUNT", .code = 154, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1047 },
    // [spec/render_spec.toml:1053] opcode F64_ADD (0x00A0)
    .{ .name = "F64_ADD", .code = 160, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1053 },
    // [spec/render_spec.toml:1059] opcode F64_SUB (0x00A1)
    .{ .name = "F64_SUB", .code = 161, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1059 },
    // [spec/render_spec.toml:1065] opcode F64_MUL (0x00A2)
    .{ .name = "F64_MUL", .code = 162, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1065 },
    // [spec/render_spec.toml:1071] opcode F64_DIV (0x00A3)
    .{ .name = "F64_DIV", .code = 163, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1071 },
    // [spec/render_spec.toml:1077] opcode F64_SQRT (0x00A4)
    .{ .name = "F64_SQRT", .code = 164, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1077 },
    // [spec/render_spec.toml:1083] opcode F64_EQ (0x00A5)
    .{ .name = "F64_EQ", .code = 165, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1083 },
    // [spec/render_spec.toml:1089] opcode F64_NE (0x00A6)
    .{ .name = "F64_NE", .code = 166, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1089 },
    // [spec/render_spec.toml:1095] opcode F64_LT (0x00A7)
    .{ .name = "F64_LT", .code = 167, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1095 },
    // [spec/render_spec.toml:1101] opcode F64_GT (0x00A8)
    .{ .name = "F64_GT", .code = 168, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1101 },
    // [spec/render_spec.toml:1107] opcode F64_LE (0x00A9)
    .{ .name = "F64_LE", .code = 169, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1107 },
    // [spec/render_spec.toml:1113] opcode F64_GE (0x00AA)
    .{ .name = "F64_GE", .code = 170, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1113 },
    // [spec/render_spec.toml:1119] opcode F64_SIN (0xFE0F)
    .{ .name = "F64_SIN", .code = 65039, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1119 },
    // [spec/render_spec.toml:1125] opcode F64_COS (0xFE10)
    .{ .name = "F64_COS", .code = 65040, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1125 },
    // [spec/render_spec.toml:1137] opcode MATH_EXT (0xFE11)
    .{ .name = "MATH_EXT", .code = 65041, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1137 },
    // [spec/render_spec.toml:1147] opcode PUSH64 (0xFE12)
    .{ .name = "PUSH64", .code = 65042, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1147 },
    // [spec/render_spec.toml:1153] opcode I2F64 (0x00AB)
    .{ .name = "I2F64", .code = 171, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1153 },
    // [spec/render_spec.toml:1159] opcode F642I (0x00AC)
    .{ .name = "F642I", .code = 172, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1159 },
    // [spec/render_spec.toml:1165] opcode FIX2F64 (0x00AD)
    .{ .name = "FIX2F64", .code = 173, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1165 },
    // [spec/render_spec.toml:1171] opcode F642FIX (0x00AE)
    .{ .name = "F642FIX", .code = 174, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1171 },
    // [spec/render_spec.toml:1177] opcode F322F64 (0x00AF)
    .{ .name = "F322F64", .code = 175, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1177 },
    // [spec/render_spec.toml:1183] opcode F642F32 (0x00B0)
    .{ .name = "F642F32", .code = 176, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1183 },
    // [spec/render_spec.toml:1189] opcode VEC4F_ADD (0x00B1)
    .{ .name = "VEC4F_ADD", .code = 177, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1189 },
    // [spec/render_spec.toml:1195] opcode VEC4F_SUB (0x00B2)
    .{ .name = "VEC4F_SUB", .code = 178, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1195 },
    // [spec/render_spec.toml:1201] opcode VEC4F_MUL (0x00B3)
    .{ .name = "VEC4F_MUL", .code = 179, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1201 },
    // [spec/render_spec.toml:1207] opcode VEC4F_DOT (0x00B4)
    .{ .name = "VEC4F_DOT", .code = 180, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1207 },
    // [spec/render_spec.toml:1213] opcode VEC4U_ADD (0x00B5)
    .{ .name = "VEC4U_ADD", .code = 181, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1213 },
    // [spec/render_spec.toml:1219] opcode VEC4U_PACK (0x00B6)
    .{ .name = "VEC4U_PACK", .code = 182, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1219 },
    // [spec/render_spec.toml:1225] opcode VEC4U_UNPACK (0x00B7)
    .{ .name = "VEC4U_UNPACK", .code = 183, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1225 },
    // [spec/render_spec.toml:1231] opcode TRY (0x00B8)
    .{ .name = "TRY", .code = 184, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1231 },
    // [spec/render_spec.toml:1237] opcode TRY_END (0x00B9)
    .{ .name = "TRY_END", .code = 185, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1237 },
    // [spec/render_spec.toml:1243] opcode THROW (0x00BA)
    .{ .name = "THROW", .code = 186, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1243 },
    // [spec/render_spec.toml:1249] opcode DROP (0x00BB)
    .{ .name = "DROP", .code = 187, .tier = "llvm", .reserved = false, .wire_min_ver = 0, .spec_line = 1249 },
    // [spec/render_spec.toml:1255] opcode PL_LD64 (0x00BC)
    .{ .name = "PL_LD64", .code = 188, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1255 },
    // [spec/render_spec.toml:1261] opcode PL_ST64 (0x00BD)
    .{ .name = "PL_ST64", .code = 189, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1261 },
    // [spec/render_spec.toml:1267] opcode SEL_W (0x00BE)
    .{ .name = "SEL_W", .code = 190, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1267 },
    // [spec/render_spec.toml:1273] opcode VEC4F_DIV (0x00BF)
    .{ .name = "VEC4F_DIV", .code = 191, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1273 },
    // [spec/render_spec.toml:1279] opcode PL_LD4 (0x00C0)
    .{ .name = "PL_LD4", .code = 192, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1279 },
    // [spec/render_spec.toml:1285] opcode PL_ST4 (0x00C1)
    .{ .name = "PL_ST4", .code = 193, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1285 },
    // [spec/render_spec.toml:1291] opcode SPATSCAN (0x00C2)
    .{ .name = "SPATSCAN", .code = 194, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 1291 },
    // [spec/render_spec.toml:1297] opcode AREAD (0x00C3)
    .{ .name = "AREAD", .code = 195, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 1297 },
    // [spec/render_spec.toml:1303] opcode SPATSCAN_MERGED (0x00C4)
    .{ .name = "SPATSCAN_MERGED", .code = 196, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1303 },
    // [spec/render_spec.toml:1309] opcode DRAW3DIT (0x00C5)
    .{ .name = "DRAW3DIT", .code = 197, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1309 },
    // [spec/render_spec.toml:1315] opcode I64_ADD (0x00C6)
    .{ .name = "I64_ADD", .code = 198, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1315 },
    // [spec/render_spec.toml:1321] opcode I64_SUB (0x00C7)
    .{ .name = "I64_SUB", .code = 199, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1321 },
    // [spec/render_spec.toml:1327] opcode I64_MUL (0x00C8)
    .{ .name = "I64_MUL", .code = 200, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1327 },
    // [spec/render_spec.toml:1333] opcode I64_DIV_S (0x00C9)
    .{ .name = "I64_DIV_S", .code = 201, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1333 },
    // [spec/render_spec.toml:1339] opcode I64_DIV_U (0x00CA)
    .{ .name = "I64_DIV_U", .code = 202, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1339 },
    // [spec/render_spec.toml:1345] opcode I64_MOD_S (0x00CB)
    .{ .name = "I64_MOD_S", .code = 203, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1345 },
    // [spec/render_spec.toml:1351] opcode I64_MOD_U (0x00CC)
    .{ .name = "I64_MOD_U", .code = 204, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1351 },
    // [spec/render_spec.toml:1357] opcode I64_NEG (0x00CD)
    .{ .name = "I64_NEG", .code = 205, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1357 },
    // [spec/render_spec.toml:1363] opcode I64_SHL (0x00CE)
    .{ .name = "I64_SHL", .code = 206, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1363 },
    // [spec/render_spec.toml:1369] opcode I64_SHR_S (0x00CF)
    .{ .name = "I64_SHR_S", .code = 207, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1369 },
    // [spec/render_spec.toml:1375] opcode I64_SHR_U (0x00D0)
    .{ .name = "I64_SHR_U", .code = 208, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1375 },
    // [spec/render_spec.toml:1381] opcode I64_AND (0x00D1)
    .{ .name = "I64_AND", .code = 209, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1381 },
    // [spec/render_spec.toml:1387] opcode I64_OR (0x00D2)
    .{ .name = "I64_OR", .code = 210, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1387 },
    // [spec/render_spec.toml:1393] opcode I64_XOR (0x00D3)
    .{ .name = "I64_XOR", .code = 211, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1393 },
    // [spec/render_spec.toml:1399] opcode I64_EQ (0x00D4)
    .{ .name = "I64_EQ", .code = 212, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1399 },
    // [spec/render_spec.toml:1405] opcode I64_NE (0x00D5)
    .{ .name = "I64_NE", .code = 213, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1405 },
    // [spec/render_spec.toml:1411] opcode I64_LT_S (0x00D6)
    .{ .name = "I64_LT_S", .code = 214, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1411 },
    // [spec/render_spec.toml:1417] opcode I64_LT_U (0x00D7)
    .{ .name = "I64_LT_U", .code = 215, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1417 },
    // [spec/render_spec.toml:1423] opcode I64_GT_S (0x00D8)
    .{ .name = "I64_GT_S", .code = 216, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1423 },
    // [spec/render_spec.toml:1429] opcode I64_GT_U (0x00D9)
    .{ .name = "I64_GT_U", .code = 217, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1429 },
    // [spec/render_spec.toml:1435] opcode I64_LE_S (0x00DA)
    .{ .name = "I64_LE_S", .code = 218, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1435 },
    // [spec/render_spec.toml:1441] opcode I64_LE_U (0x00DB)
    .{ .name = "I64_LE_U", .code = 219, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1441 },
    // [spec/render_spec.toml:1447] opcode I64_GE_S (0x00DC)
    .{ .name = "I64_GE_S", .code = 220, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1447 },
    // [spec/render_spec.toml:1453] opcode I64_GE_U (0x00DD)
    .{ .name = "I64_GE_U", .code = 221, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1453 },
    // [spec/render_spec.toml:1459] opcode I2I64 (0x00DE)
    .{ .name = "I2I64", .code = 222, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1459 },
    // [spec/render_spec.toml:1465] opcode I642I (0x00DF)
    .{ .name = "I642I", .code = 223, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1465 },
    // [spec/render_spec.toml:1471] opcode U2I64 (0x00E0)
    .{ .name = "U2I64", .code = 224, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1471 },
    // [spec/render_spec.toml:1477] opcode F642I64 (0x00E1)
    .{ .name = "F642I64", .code = 225, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1477 },
    // [spec/render_spec.toml:1483] opcode I642F64 (0x00E2)
    .{ .name = "I642F64", .code = 226, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1483 },
    // [spec/render_spec.toml:1489] opcode U642F64 (0x00E3)
    .{ .name = "U642F64", .code = 227, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1489 },
    // [spec/render_spec.toml:1495] opcode F642U64 (0x00E4)
    .{ .name = "F642U64", .code = 228, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1495 },
    // [spec/render_spec.toml:1501] opcode DRAWQ (0x00E5)
    .{ .name = "DRAWQ", .code = 229, .tier = "all", .reserved = false, .wire_min_ver = 18, .spec_line = 1501 },
    // [spec/render_spec.toml:1512] opcode DRAWQ_OBOX (0xFE08)
    .{ .name = "DRAWQ_OBOX", .code = 65032, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1512 },
    // [spec/render_spec.toml:1522] opcode DRAWQ_TMESH (0xFE09)
    .{ .name = "DRAWQ_TMESH", .code = 65033, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1522 },
    // [spec/render_spec.toml:1532] opcode DRAWQ_TERRAIN (0xFE0A)
    .{ .name = "DRAWQ_TERRAIN", .code = 65034, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1532 },
    // [spec/render_spec.toml:1542] opcode DRAWQ_LIGHT (0xFE0B)
    .{ .name = "DRAWQ_LIGHT", .code = 65035, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1542 },
    // [spec/render_spec.toml:1562] opcode DRAWQ_SPOT (0xFE0C)
    .{ .name = "DRAWQ_SPOT", .code = 65036, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1562 },
    // [spec/render_spec.toml:1572] opcode DRAWQ_SUN (0xFE0D)
    .{ .name = "DRAWQ_SUN", .code = 65037, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1572 },
    // [spec/render_spec.toml:1582] opcode PHYS_RESET (0x00EA)
    .{ .name = "PHYS_RESET", .code = 234, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1582 },
    // [spec/render_spec.toml:1588] opcode PHYS_ADD_BOX (0x00EB)
    .{ .name = "PHYS_ADD_BOX", .code = 235, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1588 },
    // [spec/render_spec.toml:1594] opcode PHYS_ADD_SPHERE (0x00EC)
    .{ .name = "PHYS_ADD_SPHERE", .code = 236, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1594 },
    // [spec/render_spec.toml:1600] opcode PHYS_ADD_CAPSULE (0x00ED)
    .{ .name = "PHYS_ADD_CAPSULE", .code = 237, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1600 },
    // [spec/render_spec.toml:1606] opcode PHYS_OVERLAP (0x00EE)
    .{ .name = "PHYS_OVERLAP", .code = 238, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1606 },
    // [spec/render_spec.toml:1612] opcode PHYS_RAY (0x00EF)
    .{ .name = "PHYS_RAY", .code = 239, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1612 },
    // [spec/render_spec.toml:1618] opcode PHYS_HIT (0x009B)
    .{ .name = "PHYS_HIT", .code = 155, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1618 },
    // [spec/render_spec.toml:1624] opcode PHYS_RAY_HIT (0x009C)
    .{ .name = "PHYS_RAY_HIT", .code = 156, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1624 },
    // [spec/render_spec.toml:1630] opcode PHYS_STATUS (0x009D)
    .{ .name = "PHYS_STATUS", .code = 157, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1630 },
    // [spec/render_spec.toml:1649] opcode PHYS_GRAVITY (0x009E)
    .{ .name = "PHYS_GRAVITY", .code = 158, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1649 },
    // [spec/render_spec.toml:1655] opcode PHYS_ADD_BODY (0x009F)
    .{ .name = "PHYS_ADD_BODY", .code = 159, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1655 },
    // [spec/render_spec.toml:1661] opcode PHYS_BODY (0x0075)
    .{ .name = "PHYS_BODY", .code = 117, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1661 },
    // [spec/render_spec.toml:1680] opcode STR_SET (0x00F0)
    .{ .name = "STR_SET", .code = 240, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1680 },
    // [spec/render_spec.toml:1686] opcode STR_APPEND (0x00F1)
    .{ .name = "STR_APPEND", .code = 241, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1686 },
    // [spec/render_spec.toml:1692] opcode STR_CLEAR (0x00F2)
    .{ .name = "STR_CLEAR", .code = 242, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1692 },
    // [spec/render_spec.toml:1698] opcode STR_INT (0x00F3)
    .{ .name = "STR_INT", .code = 243, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1698 },
    // [spec/render_spec.toml:1718] opcode AUDIO_RESET (0x00F4)
    .{ .name = "AUDIO_RESET", .code = 244, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1718 },
    // [spec/render_spec.toml:1724] opcode AUDIO_LOAD (0x00F5)
    .{ .name = "AUDIO_LOAD", .code = 245, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1724 },
    // [spec/render_spec.toml:1730] opcode AUDIO_PLAY (0x00F6)
    .{ .name = "AUDIO_PLAY", .code = 246, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1730 },
    // [spec/render_spec.toml:1736] opcode AUDIO_STOP (0x00F7)
    .{ .name = "AUDIO_STOP", .code = 247, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1736 },
    // [spec/render_spec.toml:1742] opcode AUDIO_GAIN (0x00F8)
    .{ .name = "AUDIO_GAIN", .code = 248, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1742 },
    // [spec/render_spec.toml:1748] opcode AUDIO_MIX (0x00F9)
    .{ .name = "AUDIO_MIX", .code = 249, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1748 },
    // [spec/render_spec.toml:1765] opcode AUDIO_PLAY_AT (0x00FA)
    .{ .name = "AUDIO_PLAY_AT", .code = 250, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1765 },
    // [spec/render_spec.toml:1771] opcode AUDIO_LISTENER (0x00FB)
    .{ .name = "AUDIO_LISTENER", .code = 251, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1771 },
    // [spec/render_spec.toml:1790] opcode LIGHT_RADIUS (0x00FC)
    .{ .name = "LIGHT_RADIUS", .code = 252, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1790 },
    // [spec/render_spec.toml:1796] opcode SHADOW_PCSS (0x00FD)
    .{ .name = "SHADOW_PCSS", .code = 253, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1796 },
    // [spec/render_spec.toml:1808] opcode SHADOW_CASTERS (0xFE00)
    .{ .name = "SHADOW_CASTERS", .code = 65024, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1808 },
    // [spec/render_spec.toml:1818] opcode DD_FMA (0xFE20)
    .{ .name = "DD_FMA", .code = 65056, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1818 },
    // [spec/render_spec.toml:1824] opcode RET_DD (0xFE21)
    .{ .name = "RET_DD", .code = 65057, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1824 },
    // [spec/render_spec.toml:1830] opcode RET_GET_DD (0xFE22)
    .{ .name = "RET_GET_DD", .code = 65058, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1830 },
    // [spec/render_spec.toml:1839] opcode I64_FROM_FIXED (0xFE23)
    .{ .name = "I64_FROM_FIXED", .code = 65059, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1839 },
    // [spec/render_spec.toml:1851] opcode DD_FROM_Q32 (0xFE24)
    .{ .name = "DD_FROM_Q32", .code = 65060, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1851 },
    // [spec/render_spec.toml:1857] opcode Q32_FROM_DD (0xFE25)
    .{ .name = "Q32_FROM_DD", .code = 65061, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1857 },
    // [spec/render_spec.toml:1866] opcode SIM_SEED (0xFE01)
    .{ .name = "SIM_SEED", .code = 65025, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1866 },
    // [spec/render_spec.toml:1872] opcode SIM_RANDOM (0xFE02)
    .{ .name = "SIM_RANDOM", .code = 65026, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1872 },
    // [spec/render_spec.toml:1878] opcode SIM_RNG_U32 (0xFE03)
    .{ .name = "SIM_RNG_U32", .code = 65027, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1878 },
    // [spec/render_spec.toml:1884] opcode SIM_CLOCK (0xFE04)
    .{ .name = "SIM_CLOCK", .code = 65028, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1884 },
    // [spec/render_spec.toml:1890] opcode SIM_MATH (0xFE05)
    .{ .name = "SIM_MATH", .code = 65029, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1890 },
    // [spec/render_spec.toml:1896] opcode SIM_GRID (0xFE06)
    .{ .name = "SIM_GRID", .code = 65030, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1896 },
    // [spec/render_spec.toml:1905] opcode DOM_OP (0xFE07)
    .{ .name = "DOM_OP", .code = 65031, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1905 },
    // [spec/render_spec.toml:1914] opcode LUA_OP (0xFE0E)
    .{ .name = "LUA_OP", .code = 65038, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1914 },
};

/// look up an opcode by wire byte (the gates' consumer)
pub fn opByCode(c: u16) ?*const OpcodeSpec {
    for (&opcodes) |*oc| {
        if (oc.code == c) return oc;
    }
    return null;
}

// ---------------------------------------------------------------------------
// THE CROSS-PINS (R3): if the spec and the handwritten runtime ever
// disagree, the BUILD stops here — not at a rendered pixel
// ---------------------------------------------------------------------------
comptime {
    // every spec wire byte IS the mosaic.Kind discriminant named by
    // zig_kind — the drift alarm between spec and solver
    for (prims) |p| {
        if (!p.analytic) continue; // mesh: the meshlet path, no analytic Kind
        if (@intFromEnum(@field(mosaic.Kind, p.zig_kind)) != p.wire)
            @compileError("spec/render_spec.toml: primitive '" ++ p.name ++ "' wire byte != mosaic.Kind." ++ p.zig_kind ++ "'s discriminant (spec line " ++ std.fmt.comptimePrint("{d}", .{p.spec_line}) ++ ")");
    }
    // unique wire bytes + unique names
    for (prims, 0..) |a, i| {
        for (prims[i + 1 ..]) |b| {
            if (a.wire == b.wire)
                @compileError("spec/render_spec.toml: duplicate primitive wire byte (" ++ std.fmt.comptimePrint("{d}", .{a.wire}) ++ ")");
            if (std.mem.eql(u8, a.name, b.name))
                @compileError("spec/render_spec.toml: duplicate primitive name '" ++ a.name ++ "'");
        }
    }
    // the drawq row ABI: 24 B packed, the token at offset 20 (the
    // Staged-B contract — pinned here AND in drawq_plane.zig)
    if (@sizeOf(drawq.Row) != 24)
        @compileError("drawq.Row drifted from the spec's 24 B packed row ABI");
    if (@offsetOf(drawq.Row, "token") != 20)
        @compileError("drawq.Row.token drifted from offset 20 (the 24 B packed row ABI)");
    // v81: every NON-RESERVED spec opcode's code IS core.zig's OP_*
    // constant — the drift alarm between the generated table and the
    // handwritten interpreter-side constants (Rust and Zig both keep a
    // full OP table; the manifest is the one source of both)
    for (opcodes) |oc| {
        if (oc.reserved) continue;
        const cname = "OP_" ++ oc.name;
        if (!@hasDecl(core, cname))
            @compileError("spec/render_spec.toml: opcode '" ++ oc.name ++ "' (line " ++ std.fmt.comptimePrint("{d}", .{oc.spec_line}) ++ ") has no core.zig OP_* constant — add the interpreter-side constant or mark the slot reserved");
        if (@field(core, cname) != oc.code)
            @compileError("spec/render_spec.toml: opcode '" ++ oc.name ++ "' code != core.zig." ++ cname ++ " (spec line " ++ std.fmt.comptimePrint("{d}", .{oc.spec_line}) ++ ")");
    }
}
