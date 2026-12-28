// F3: compiler-side decimal -> double-double literal conversion. Host-only
// (never shipped to the runtime); uses IEEE f64 arithmetic + fused multiply-add
// to build the canonical pair (hi, lo). Mirrors runtime/src/ddmath.zig's
// fromString so source literals land on the same nearest-dd value.

#[derive(Clone, Copy)]
struct DD { hi: f64, lo: f64 }

#[inline]
fn two_sum(a: f64, b: f64) -> DD {
    let s = a + b;
    let bb = s - a;
    let e = (a - (s - bb)) + (b - bb);
    DD { hi: s, lo: e }
}
#[inline]
fn quick_two_sum(a: f64, b: f64) -> DD {
    let s = a + b;
    let e = b - (s - a);
    DD { hi: s, lo: e }
}
#[inline]
fn two_prod(a: f64, b: f64) -> DD {
    let p = a * b;
    let e = a.mul_add(b, -p);
    DD { hi: p, lo: e }
}
fn add(a: DD, b: DD) -> DD {
    let s = two_sum(a.hi, b.hi);
    let e = s.lo + a.lo + b.lo;
    quick_two_sum(s.hi, e)
}
fn neg(a: DD) -> DD { DD { hi: -a.hi, lo: -a.lo } }
fn mul_f64(a: DD, b: f64) -> DD {
    let p = two_prod(a.hi, b);
    quick_two_sum(p.hi, p.lo + a.lo * b)
}
fn mul(a: DD, b: DD) -> DD {
    let p = two_prod(a.hi, b.hi);
    let e = p.lo + a.hi * b.lo + a.lo * b.hi + a.lo * b.lo;
    quick_two_sum(p.hi, e)
}
fn div(a: DD, b: DD) -> DD {
    let q1 = a.hi / b.hi;
    let r = add(a, neg(mul_f64(b, q1)));
    let q2 = r.hi / b.hi;
    let r2 = add(r, neg(mul_f64(b, q2)));
    let q3 = r2.hi / b.hi;
    let q = quick_two_sum(q1, q2);
    add(q, DD { hi: q3, lo: 0.0 })
}
fn pow10(e: i32) -> DD {
    const P10: [f64; 23] = [
        1.0, 1.0e1, 1.0e2, 1.0e3, 1.0e4, 1.0e5, 1.0e6, 1.0e7,
        1.0e8, 1.0e9, 1.0e10, 1.0e11, 1.0e12, 1.0e13, 1.0e14,
        1.0e15, 1.0e16, 1.0e17, 1.0e18, 1.0e19, 1.0e20, 1.0e21, 1.0e22,
    ];
    let mut k = e;
    let mut r = DD { hi: 1.0, lo: 0.0 };
    let negf = k < 0;
    if negf { k = -k; }
    while k > 22 { r = mul(r, DD { hi: P10[22], lo: 0.0 }); k -= 22; }
    r = mul(r, DD { hi: P10[k as usize], lo: 0.0 });
    if negf { div(DD { hi: 1.0, lo: 0.0 }, r) } else { r }
}

/// Parse a decimal literal string (the numeric text before the `dd` suffix)
/// into the canonical double-double pair bits (hi, lo). Malformed input
/// returns None (the lexer reports a clean error).
pub fn parse_dd_literal(text: &str) -> Option<(u64, u64)> {
    let b = text.as_bytes();
    let mut i = 0usize;
    let mut negf = false;
    if i < b.len() && (b[i] == b'+' || b[i] == b'-') { negf = b[i] == b'-'; i += 1; }
    let mut digits: Vec<u8> = Vec::new();
    let mut seen_dot = false;
    let mut frac_digits: i32 = 0;
    let mut any = false;
    while i < b.len() {
        let ch = b[i];
        if ch.is_ascii_digit() {
            any = true;
            digits.push(ch - b'0');
            if seen_dot { frac_digits += 1; }
        } else if ch == b'.' && !seen_dot {
            seen_dot = true;
        } else if ch == b'e' || ch == b'E' {
            i += 1;
            break;
        } else { break; }
        i += 1;
    }
    if !any { return None; }
    let mut exp10: i32 = -frac_digits;
    if i < b.len() && (b[i] == b'+' || b[i] == b'-' || b[i].is_ascii_digit()) {
        let mut eneg = false;
        if b[i] == b'+' || b[i] == b'-' { eneg = b[i] == b'-'; i += 1; }
        let mut ev: i32 = 0;
        let mut eany = false;
        while i < b.len() && b[i].is_ascii_digit() {
            eany = true;
            if ev < 100000 { ev = ev * 10 + (b[i] - b'0') as i32; }
            i += 1;
        }
        if !eany { return None; }
        exp10 += if eneg { -ev } else { ev };
    }
    let mut start = 0usize;
    while start < digits.len() && digits[start] == 0 { start += 1; }
    if start == digits.len() {
        let hi = if negf { -0.0f64 } else { 0.0f64 };
        return Some((hi.to_bits(), 0));
    }
    let mut sig = &digits[start..];
    if sig.len() > 34 { sig = &sig[..34]; }
    let mut ten_pow: i32 = exp10 + (digits.len() - start) as i32;
    let mut m = DD { hi: 0.0, lo: 0.0 };
    let mut pos = 0usize;
    while pos < sig.len() {
        let take = std::cmp::min(9, sig.len() - pos);
        let mut chunk: u64 = 0;
        for k in 0..take { chunk = chunk * 10 + sig[pos + k] as u64; }
        let mul10: u64 = match take {
            1 => 10, 2 => 100, 3 => 1000, 4 => 10000, 5 => 100000,
            6 => 1000000, 7 => 10000000, 8 => 100000000, _ => 1000000000,
        };
        if pos == 0 {
            m = DD { hi: chunk as f64, lo: 0.0 };
        } else {
            m = add(mul_f64(m, mul10 as f64), DD { hi: chunk as f64, lo: 0.0 });
        }
        pos += take;
    }
    ten_pow -= sig.len() as i32;
    let mut r = mul(m, pow10(ten_pow));
    if negf { r = neg(r); }
    let c = add(r, DD { hi: 0.0, lo: 0.0 });
    Some((c.hi.to_bits(), c.lo.to_bits()))
}
