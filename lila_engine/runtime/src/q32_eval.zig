//! F5b evaluation surface: Q32.32 fixed-point + i64 integer kernels.
//! Op ids for Q32.32 match the [[q32_math]] MATH_EXT sub-opcodes (64..74).
//! Op ids for i64 are local: 0 mul, 1 div_s, 2 div_u, 3 mod_s, 4 mod_u.
//! Every arm calls the same q32.zig / core.zig entry the VM and AOT bridge use.
const q32 = @import("q32.zig");
const c = @import("core.zig");

fn evalQ32(op: u32, a: i64, b: i64) i64 {
    return switch (op) {
        64 => q32.rawAdd(a, b),
        65 => q32.rawSub(a, b),
        66 => q32.rawMul(a, b),
        67 => q32.rawDiv(a, b),
        68 => q32.rawSqrt(a),
        69 => q32.rawEq(a, b),
        70 => q32.rawNe(a, b),
        71 => q32.rawLt(a, b),
        72 => q32.rawGt(a, b),
        73 => q32.rawLe(a, b),
        74 => q32.rawGe(a, b),
        else => 0,
    };
}

fn evalLegacy(op: u32, a: i32, b: i32) i32 {
    return switch (op) {
        0 => a +% b,
        1 => a -% b,
        2 => c.mulF(a, b),
        3 => c.divF(a, b),
        else => 0,
    };
}

fn evalI64(op: u32, a: u64, b: u64) u64 {
    return switch (op) {
        0 => c.i64Mul(a, b),
        1 => c.i64DivS(a, b),
        2 => c.i64DivU(a, b),
        3 => c.i64ModS(a, b),
        4 => c.i64ModU(a, b),
        else => 0,
    };
}

export fn f5b_q32_eval(op: u32, a: i64, b: i64) i64 {
    return evalQ32(op, a, b);
}

export fn f5b_i64_eval(op: u32, a: u64, b: u64) u64 {
    return evalI64(op, a, b);
}

export fn f5b_legacy_eval(op: u32, a: i32, b: i32) i32 {
    return evalLegacy(op, a, b);
}

export fn f5b_q32_wasm(op: u32, a: i64, b: i64) i64 {
    return evalQ32(op, a, b);
}

export fn f5b_i64_wasm(op: u32, a: u64, b: u64) u64 {
    return evalI64(op, a, b);
}

export fn f5b_legacy_wasm(op: u32, a: i32, b: i32) i32 {
    return evalLegacy(op, a, b);
}
