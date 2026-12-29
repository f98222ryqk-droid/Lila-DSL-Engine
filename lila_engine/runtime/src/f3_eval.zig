// F3 double-double evaluation surface. Sub-op ids match [[dd_math]] rows in
// spec/render_spec.toml (MATH_EXT sub-opcode space, ids 49..64).
const dd = @import("ddmath.zig");

fn store(out_hi: *u64, out_lo: *u64, r: dd.DD) void {
    out_hi.* = @bitCast(r.hi);
    out_lo.* = @bitCast(r.lo);
}

pub fn eval(op: u32, ah: u64, al: u64, bh: u64, bl: u64, out_hi: *u64, out_lo: *u64) void {
    const a: dd.DD = dd.DD{ .hi = @bitCast(ah), .lo = @bitCast(al) };
    const b: dd.DD = dd.DD{ .hi = @bitCast(bh), .lo = @bitCast(bl) };
    switch (op) {
        49 => store(out_hi, out_lo, dd.add(a, b)),
        50 => store(out_hi, out_lo, dd.sub(a, b)),
        51 => store(out_hi, out_lo, dd.mul(a, b)),
        52 => store(out_hi, out_lo, dd.div(a, b)),
        53 => store(out_hi, out_lo, dd.sqrt(a)),
        54 => store(out_hi, out_lo, dd.negDD(a)),
        55 => store(out_hi, out_lo, dd.absDD(a)),
        56 => { out_hi.* = @bitCast(@as(i64, dd.cmp(a, b))); out_lo.* = 0; },
        57 => store(out_hi, out_lo, dd.fromF64(@bitCast(ah))),
        58 => { out_hi.* = @bitCast(dd.toF64(a)); out_lo.* = 0; },
        59 => store(out_hi, out_lo, dd.fromI64(@bitCast(ah))),
        60 => { out_hi.* = @bitCast(dd.toI64(a)); out_lo.* = 0; },
        61 => store(out_hi, out_lo, dd.fromF32(@truncate(ah))),
        62 => { out_hi.* = dd.toF32(a); out_lo.* = 0; },
        63 => {
            dd.print(a);
            store(out_hi, out_lo, a);
        },
        64 => store(out_hi, out_lo, dd.fmaDD(a, b, dd.DD{ .hi = @bitCast(ah), .lo = @bitCast(al) })),
        else => store(out_hi, out_lo, dd.nanDD()),
    }
}

export fn f3_eval(op: u32, ah: u64, al: u64, bh: u64, bl: u64, out_hi: *u64, out_lo: *u64) void {
    eval(op, ah, al, bh, bl, out_hi, out_lo);
}

/// F6 native oracle surface for single-rounded fmaDD: exact a*b + c, rounded
/// once to canonical dd (same kernel the VM/C/LLVM DD_FMA leaf calls).
export fn f3_fma(ah: u64, al: u64, bh: u64, bl: u64, ch: u64, cl: u64, out_hi: *u64, out_lo: *u64) void {
    const a = dd.DD{ .hi = @bitCast(ah), .lo = @bitCast(al) };
    const b = dd.DD{ .hi = @bitCast(bh), .lo = @bitCast(bl) };
    const c = dd.DD{ .hi = @bitCast(ch), .lo = @bitCast(cl) };
    store(out_hi, out_lo, dd.fmaDD(a, b, c));
}

/// F6c native oracle: exact Q32.32 raw -> canonical dd bits.
export fn f3_q32_to_dd(raw: i64, out_hi: *u64, out_lo: *u64) void {
    const r = dd.fromQ32(raw);
    out_hi.* = @bitCast(r.hi);
    out_lo.* = @bitCast(r.lo);
}

/// F6c native oracle: dd -> Q32.32 raw (trunc toward zero, one step from
/// hi+lo); out_ok is 0 when the input is rejected (out of range / NaN / Inf).
export fn f3_dd_to_q32(ah: u64, al: u64, out_ok: *u32) i64 {
    const a = dd.DD{ .hi = @bitCast(ah), .lo = @bitCast(al) };
    if (dd.toQ32(a)) |r| {
        out_ok.* = 1;
        return r;
    }
    out_ok.* = 0;
    return 0;
}

export fn f3_from_string(s: [*]const u8, len: u32, out_hi: *u64, out_lo: *u64) void {
    const r = dd.fromString(s[0..len]);
    out_hi.* = @bitCast(r.hi);
    out_lo.* = @bitCast(r.lo);
}

export fn f3_to_string(hi: u64, lo: u64, buf: [*]u8, cap: u32) u32 {
    var b: [128]u8 = undefined;
    const r = dd.toString(dd.DD{ .hi = @bitCast(hi), .lo = @bitCast(lo) }, &b);
    const n = @min(r.len, @as(usize, cap));
    @memcpy(buf[0..n], r[0..n]);
    return @intCast(n);
}

// F3 Wasm kernel surface: same eval(), returns hi in the result and the last
// lo in a module global (JS BigInt reads both without needing an allocator).
var wasm_last_lo: u64 = 0;
export fn f3_eval_wasm(op: u32, ah: u64, al: u64, bh: u64, bl: u64) u64 {
    var hi: u64 = 0;
    var lo: u64 = 0;
    eval(op, ah, al, bh, bl, &hi, &lo);
    wasm_last_lo = lo;
    return hi;
}
export fn f3_eval_lo() u64 {
    return wasm_last_lo;
}
