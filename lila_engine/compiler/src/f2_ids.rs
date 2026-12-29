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

// F3 double-double sub-opcode aliases (same 0xFE11 `a` field, ids 49..63).
pub const DD_ADD: i32 = crate::codegen::DD_ADD;
pub const DD_SUB: i32 = crate::codegen::DD_SUB;
pub const DD_MUL: i32 = crate::codegen::DD_MUL;
pub const DD_DIV: i32 = crate::codegen::DD_DIV;
pub const DD_SQRT: i32 = crate::codegen::DD_SQRT;
pub const DD_NEG: i32 = crate::codegen::DD_NEG;
pub const DD_ABS: i32 = crate::codegen::DD_ABS;
pub const DD_CMP: i32 = crate::codegen::DD_CMP;
pub const DD_FROM_F64: i32 = crate::codegen::DD_FROM_F64;
pub const DD_TO_F64: i32 = crate::codegen::DD_TO_F64;
pub const DD_FROM_I64: i32 = crate::codegen::DD_FROM_I64;
pub const DD_TO_I64: i32 = crate::codegen::DD_TO_I64;
pub const DD_FROM_F32: i32 = crate::codegen::DD_FROM_F32;
pub const DD_TO_F32: i32 = crate::codegen::DD_TO_F32;
pub const DD_PRINT: i32 = crate::codegen::DD_PRINT;

// F5b Q32.32 sub-opcode aliases (same 0xFE11 `a` field, ids 64..74).
pub const Q32_ADD: i32 = crate::codegen::Q32_ADD;
pub const Q32_SUB: i32 = crate::codegen::Q32_SUB;
pub const Q32_MUL: i32 = crate::codegen::Q32_MUL;
pub const Q32_DIV: i32 = crate::codegen::Q32_DIV;
pub const Q32_SQRT: i32 = crate::codegen::Q32_SQRT;
pub const Q32_EQ: i32 = crate::codegen::Q32_EQ;
pub const Q32_NE: i32 = crate::codegen::Q32_NE;
pub const Q32_LT: i32 = crate::codegen::Q32_LT;
pub const Q32_GT: i32 = crate::codegen::Q32_GT;
pub const Q32_LE: i32 = crate::codegen::Q32_LE;
pub const Q32_GE: i32 = crate::codegen::Q32_GE;
