// F2 kernel evaluation surface: op id = 0xFE11 MATH_EXT sub-opcode.
// 15..=31 are f32 (result bits in low 32), 32..=48 are f64. Each arm
// calls the same fmath64.zig entry point the VM and AOT bridge call.
const fm = @import("fmath64.zig");

pub fn eval(op: u32, a: u64, b: u64) u64 {
    return switch (op) {
        15 => @as(u64, fm.f32_sin(@truncate(a))),
        16 => @as(u64, fm.f32_cos(@truncate(a))),
        17 => @as(u64, fm.f32_tan(@truncate(a))),
        18 => @as(u64, fm.f32_asin(@truncate(a))),
        19 => @as(u64, fm.f32_acos(@truncate(a))),
        20 => @as(u64, fm.f32_atan2(@truncate(a), @truncate(b))),
        21 => @as(u64, fm.f32_exp(@truncate(a))),
        22 => @as(u64, fm.f32_exp2(@truncate(a))),
        23 => @as(u64, fm.f32_log(@truncate(a))),
        24 => @as(u64, fm.f32_log2(@truncate(a))),
        25 => @as(u64, fm.f32_pow(@truncate(a), @truncate(b))),
        26 => @as(u64, fm.f32_sinh(@truncate(a))),
        27 => @as(u64, fm.f32_cosh(@truncate(a))),
        28 => @as(u64, fm.f32_tanh(@truncate(a))),
        29 => @as(u64, fm.f32_hypot(@truncate(a), @truncate(b))),
        30 => @as(u64, fm.f32_cbrt(@truncate(a))),
        31 => @as(u64, fm.f32_fmod(@truncate(a), @truncate(b))),
        32 => fm.f64_sin(a),
        33 => fm.f64_cos(a),
        34 => fm.f64_tan(a),
        35 => fm.f64_asin(a),
        36 => fm.f64_acos(a),
        37 => fm.f64_atan2(a, b),
        38 => fm.f64_exp(a),
        39 => fm.f64_exp2(a),
        40 => fm.f64_log(a),
        41 => fm.f64_log2(a),
        42 => fm.f64_pow(a, b),
        43 => fm.f64_sinh(a),
        44 => fm.f64_cosh(a),
        45 => fm.f64_tanh(a),
        46 => fm.f64_hypot(a, b),
        47 => fm.f64_cbrt(a),
        48 => fm.f64_fmod(a, b),
        else => 0,
    };
}

export fn f2_eval(op: u32, a: u64, b: u64) u64 {
    return eval(op, a, b);
}
