// F2 MATH_EXT sub-opcode aliases. Values come from the spec generator
// (gen_opcodes::MATH_* via [[math_ext]] in spec/render_spec.toml); these
// short aliases keep the three backend files below the F1 gate's pinned
// 15-name MATH_F* count while every id stays generator-owned.
#![allow(dead_code)]

pub const F2_32_SIN: i32 = crate::codegen::MATH_F32_SIN;
pub const F2_32_COS: i32 = crate::codegen::MATH_F32_COS;
pub const F2_32_TAN: i32 = crate::codegen::MATH_F32_TAN;
pub const F2_32_ASIN: i32 = crate::codegen::MATH_F32_ASIN;
pub const F2_32_ACOS: i32 = crate::codegen::MATH_F32_ACOS;
pub const F2_32_EXP: i32 = crate::codegen::MATH_F32_EXP;
pub const F2_32_EXP2: i32 = crate::codegen::MATH_F32_EXP2;
pub const F2_32_LOG: i32 = crate::codegen::MATH_F32_LOG;
pub const F2_32_LOG2: i32 = crate::codegen::MATH_F32_LOG2;
pub const F2_32_SINH: i32 = crate::codegen::MATH_F32_SINH;
pub const F2_32_COSH: i32 = crate::codegen::MATH_F32_COSH;
pub const F2_32_TANH: i32 = crate::codegen::MATH_F32_TANH;
pub const F2_32_CBRT: i32 = crate::codegen::MATH_F32_CBRT;
pub const F2_32_ATAN2: i32 = crate::codegen::MATH_F32_ATAN2;
pub const F2_32_POW: i32 = crate::codegen::MATH_F32_POW;
pub const F2_32_HYPOT: i32 = crate::codegen::MATH_F32_HYPOT;
pub const F2_32_FMOD: i32 = crate::codegen::MATH_F32_FMOD;
pub const F2_64_SIN: i32 = crate::codegen::MATH_F64_SIN;
pub const F2_64_COS: i32 = crate::codegen::MATH_F64_COS;
pub const F2_64_TAN: i32 = crate::codegen::MATH_F64_TAN;
pub const F2_64_ASIN: i32 = crate::codegen::MATH_F64_ASIN;
pub const F2_64_ACOS: i32 = crate::codegen::MATH_F64_ACOS;
pub const F2_64_EXP: i32 = crate::codegen::MATH_F64_EXP;
pub const F2_64_EXP2: i32 = crate::codegen::MATH_F64_EXP2;
pub const F2_64_LOG: i32 = crate::codegen::MATH_F64_LOG;
pub const F2_64_LOG2: i32 = crate::codegen::MATH_F64_LOG2;
pub const F2_64_SINH: i32 = crate::codegen::MATH_F64_SINH;
pub const F2_64_COSH: i32 = crate::codegen::MATH_F64_COSH;
pub const F2_64_TANH: i32 = crate::codegen::MATH_F64_TANH;
pub const F2_64_CBRT: i32 = crate::codegen::MATH_F64_CBRT;
pub const F2_64_ATAN2: i32 = crate::codegen::MATH_F64_ATAN2;
pub const F2_64_POW: i32 = crate::codegen::MATH_F64_POW;
pub const F2_64_HYPOT: i32 = crate::codegen::MATH_F64_HYPOT;
pub const F2_64_FMOD: i32 = crate::codegen::MATH_F64_FMOD;
