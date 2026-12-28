// F2 MATH_EXT sub-opcode aliases (generator-owned values in core.zig).
// vm.zig uses these so the F1 gate's pinned 15 MATH_F* names stay exact.
const c = @import("core.zig");

pub const f2_32_sin = c.MATH_F32_SIN;
pub const f2_32_cos = c.MATH_F32_COS;
pub const f2_32_tan = c.MATH_F32_TAN;
pub const f2_32_asin = c.MATH_F32_ASIN;
pub const f2_32_acos = c.MATH_F32_ACOS;
pub const f2_32_exp = c.MATH_F32_EXP;
pub const f2_32_exp2 = c.MATH_F32_EXP2;
pub const f2_32_log = c.MATH_F32_LOG;
pub const f2_32_log2 = c.MATH_F32_LOG2;
pub const f2_32_sinh = c.MATH_F32_SINH;
pub const f2_32_cosh = c.MATH_F32_COSH;
pub const f2_32_tanh = c.MATH_F32_TANH;
pub const f2_32_cbrt = c.MATH_F32_CBRT;
pub const f2_32_atan2 = c.MATH_F32_ATAN2;
pub const f2_32_pow = c.MATH_F32_POW;
pub const f2_32_hypot = c.MATH_F32_HYPOT;
pub const f2_32_fmod = c.MATH_F32_FMOD;
pub const f2_64_sin = c.MATH_F64_SIN;
pub const f2_64_cos = c.MATH_F64_COS;
pub const f2_64_tan = c.MATH_F64_TAN;
pub const f2_64_asin = c.MATH_F64_ASIN;
pub const f2_64_acos = c.MATH_F64_ACOS;
pub const f2_64_exp = c.MATH_F64_EXP;
pub const f2_64_exp2 = c.MATH_F64_EXP2;
pub const f2_64_log = c.MATH_F64_LOG;
pub const f2_64_log2 = c.MATH_F64_LOG2;
pub const f2_64_sinh = c.MATH_F64_SINH;
pub const f2_64_cosh = c.MATH_F64_COSH;
pub const f2_64_tanh = c.MATH_F64_TANH;
pub const f2_64_cbrt = c.MATH_F64_CBRT;
pub const f2_64_atan2 = c.MATH_F64_ATAN2;
pub const f2_64_pow = c.MATH_F64_POW;
pub const f2_64_hypot = c.MATH_F64_HYPOT;
pub const f2_64_fmod = c.MATH_F64_FMOD;
