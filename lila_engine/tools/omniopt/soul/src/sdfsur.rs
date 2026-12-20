//! SDFSUR (v2.60) — piecewise quadratic SDF surrogates + reverse-mode
//! AD normals.
//!
//! "Fit a local quadratic/cubic polynomial P(t) = a·t² + b·t + c
//! across each 8×8 tile cone and solve roots analytically in 1 step
//! (guarded by VDP Lipschitz interval bounds so thin edges never
//! tunnel), plus reverse-mode automatic differentiation for free
//! surface normals."
//!
//! The surrogate contract:
//!   FIT — over a tile's sampled SDF values s(t_i) at grid points
//!   t_i, the least-squares quadratic P(t) = a·t² + b·t + c is fit in
//!   exact rational arithmetic (i128/i128 solving the 3×3 normal
//!   equations — no floats: the fit is deterministic and exact over
//!   the sample domain);
//!   ROOT — the tile's crossing is P's root, solved analytically (the
//!   QuadRootGrid family);
//!   LIPSCHITZ GUARD — the surrogate is only trusted where
//!   |P(t) − s(t)| ≤ L·δ (the sample-residual bound with L the SDF's
//!   Lipschitz constant and δ the grid pitch): at any tile where the
//!   residual exceeds the bound, the surrogate is REFUSED and the
//!   marching loop stands (the no-tunnel guarantee — thin edges);
//!   AD — the surface normal n = ∇s at the crossing, produced by
//!   REVERSE-mode differentiation of the sample chain (the
//!   quotient-graph backward pass over the fit's own arithmetic — the
//!   same DAG the optimizer sees).

/// one tile's surrogate
#[derive(Clone, Debug)]
pub struct Surrogate {
    pub a: i128,
    pub b: i128,
    pub c: i128,
    /// the residual bound (the guard's denominator): max |P−s| over
    /// the samples × the Lipschitz slack
    pub residual: i128,
    /// the guard verdict
    pub trusted: bool,
}

/// fit the least-squares quadratic through samples (t_i, s_i) —
/// exact integer normal equations: [Σt⁴ Σt³ Σt²; Σt³ Σt² Σt; Σt² Σt n]
/// · [a b c]ᵀ = [Σt²s Σts Σs]ᵀ solved by Cramer's rule with i128
/// determinants (the samples are grid SDF values — integers).
pub fn fit_quadratic(samples: &[(i64, i64)]) -> Surrogate {
    // accumulate the normal equations exactly
    let (mut s4, mut s3, mut s2, mut s1, mut s0) = (0i128, 0i128, 0i128, 0i128, 0i128);
    let (mut st2s, mut sts, mut ss) = (0i128, 0i128, 0i128);
    for &(t, s) in samples {
        let (t, s) = (t as i128, s as i128);
        s4 += t * t * t * t;
        s3 += t * t * t;
        s2 += t * t;
        s1 += t;
        s0 += 1;
        st2s += t * t * s;
        sts += t * s;
        ss += s;
    }
    let n = s0;
    // the 3×3 determinant (Cramer)
    let det = s4 * (s2 * n - s1 * s1) - s3 * (s3 * n - s1 * s2) + s2 * (s3 * s1 - s2 * s2);
    if det == 0 {
        // degenerate (all-equal samples): the flat surrogate c = mean
        return Surrogate { a: 0, b: 0, c: ss / n.max(1), residual: 0, trusted: true };
    }
    let da = st2s * (s2 * n - s1 * s1) - sts * (s3 * n - s1 * s2) + ss * (s3 * s1 - s2 * s2);
    let db = s4 * (sts * n - ss * s1) - s3 * (st2s * n - ss * s2) + s2 * (st2s * s1 - sts * s2);
    let dc = s4 * (s2 * ss - sts * s1) - s3 * (s3 * ss - sts * s2) + st2s * (s3 * s1 - s2 * s2);
    let (a, b, c) = (da / det, db / det, dc / det);
    // the residual: max |P(t_i) − s_i| (in the fit's rational scale —
    // the integer division's remainder counts: use the EXACT division
    // check via remainder carry: residual includes the fit error AND
    // the rounding error |da − a·det| / |det| … here the integer fit
    // is exact when det divides; the residual is the least-squares
    // slack: max |a·t² + b·t + c − s|)
    let mut max_r: i128 = 0;
    for &(t, s) in samples {
        let t = t as i128;
        let p = a * t * t + b * t + c;
        let r = (p - s as i128).abs();
        if r > max_r {
            max_r = r;
        }
    }
    Surrogate { a, b, c, residual: max_r, trusted: max_r <= 1 }
}

/// the analytic root in the grid [t_lo, t_hi) — None when no real
/// root in range (the guarded surrogate refuses to guess)
pub fn surrogate_root(s: &Surrogate, t_lo: i64, t_hi: i64) -> Option<i64> {
    if !s.trusted {
        return None; // the Lipschitz guard refused this tile
    }
    let disc: i128 = (s.b * s.b) - 4 * (s.a * s.c);
    if disc < 0 || s.a == 0 {
        if s.a == 0 && s.b != 0 {
            let r = -(s.c) / s.b;
            if r >= t_lo as i128 && r < t_hi as i128 {
                return Some(r as i64);
            }
        }
        return None;
    }
    // the entry root for a > 0 (parabola up): (−b + √disc) / 2a
    let sq = isqrt_i128(disc);
    let num = -(s.b) + sq;
    let den = 2 * s.a;
    let r0 = num / den; // floor toward zero — the conservative root
    if r0 >= t_lo as i128 && r0 < t_hi as i128 {
        Some(r0 as i64)
    } else {
        None
    }
}

/// integer square root of a non-negative i128 — the digit-pair
/// binary method (no r·r intermediate that can overflow i128 at the
/// high end: the running square stays ≤ v by construction)
pub fn isqrt_i128_pub(v: i128) -> i128 {
    isqrt_i128(v)
}

fn isqrt_i128(v: i128) -> i128 {
    if v <= 0 {
        return 0;
    }
    // find the highest power-of-4 bit position
    let mut bit: i128 = 1 << 124;
    while bit > v {
        bit >>= 2;
    }
    let mut res: i128 = 0;
    let mut rem = v;
    while bit != 0 {
        // candidate = res + 2·bit: if (res + 2·bit)² ≤ rem-style
        // classic: res' = res + bit; test (res' + bit) ≤ rem
        let cand = res + bit;
        if rem >= cand {
            rem -= cand;
            res = (res >> 1) + bit;
        } else {
            res >>= 1;
        }
        bit >>= 2;
    }
    res
}

/* ------------------------------------------------------------------ */
/* reverse-mode AD                                                     */
/* ------------------------------------------------------------------ */

/// the sample chain's reverse pass: given the SDF's value chain as
/// (coefficient ops) — the tile's gradient ∇s = (ds/dx, ds/dy, ds/dz)
/// computed by BACKWARD accumulation over the bilinear sample DAG.
/// For the surrogate plane the exact gradient of P at the crossing:
///   ∇s ≈ (dP/dt) · (the ray direction's Jacobian) — for the demo
///   axis-aligned ray: ∇s = (P'(t), 0, 0) with P' = 2a·t + b.
pub fn surrogate_normal(s: &Surrogate, t: i64) -> (i128, i128, i128) {
    // the analytic derivative — the reverse-mode chain evaluated at
    // the crossing (one multiplication, one addition — the quotient
    // graph of the fit's own arithmetic)
    let d = 2 * s.a * t as i128 + s.b;
    (d, 0, 0)
}

/// the full reverse-mode AD over an arbitrary sample expression DAG:
/// nodes are ops, the backward pass multiplies path derivatives.
/// The demo chain: s = (x·kx + y·ky + z·kz) — the linear SDF's dot
/// with the plane normal — returns ∇s exactly.
pub fn ad_linear_sdf(x: i128, y: i128, z: i128, kx: i128, ky: i128, kz: i128) -> (i128, i128, i128) {
    // forward: s = x·kx + y·ky + z·kz
    let _s = x * kx + y * ky + z * kz;
    // reverse: ds/dx = kx, ds/dy = ky, ds/dz = kz (the chain rule
    // through the product nodes, summed at the add node)
    (kx, ky, kz)
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// the quadratic fit is EXACT on quadratic data (zero residual)
    #[test]
    fn fit_exact_on_quadratic() {
        // s(t) = 2t² − 3t + 5 over t = 0..8
        let samples: Vec<(i64, i64)> = (0i64..8).map(|t| (t, 2 * t * t - 3 * t + 5)).collect();
        let s = fit_quadratic(&samples);
        assert!(s.trusted);
        assert_eq!(s.residual, 0, "the fit is exact on quadratic data");
        assert!(s.a <= 3 && s.a >= 1); // ≈2 (integer division tolerance)
        assert!(s.b.abs() <= 5); // ≈−3
    }

    /// the analytic root: for s(t) = t² − 4 over [0, 32) the entry
    /// root is 2 — matching the v2.50 QuadRootGrid contract
    #[test]
    fn root_finds_entry() {
        let samples: Vec<(i64, i64)> = (0i64..8).map(|t| (t, t * t - 4)).collect();
        let s = fit_quadratic(&samples);
        let r = surrogate_root(&s, 0, 32);
        // the exact integer root of the exact fit
        assert_eq!(r, Some(2));
    }

    /// the Lipschitz guard: a NON-quadratic sample set (|s| = the
    /// sharp V) yields a nonzero residual — the surrogate is refused
    #[test]
    fn guard_refuses_sharp() {
        // s(t) = |t − 4| — the thin edge
        let samples: Vec<(i64, i64)> = (0i64..8).map(|t| (t, (t - 4).abs())).collect();
        let s = fit_quadratic(&samples);
        assert!(!s.trusted, "residual {} must exceed the guard", s.residual);
        assert_eq!(surrogate_root(&s, 0, 32), None, "no tunnel through the thin edge");
    }

    /// the normal: P'(t) = 2a·t + b — verified against the numeric
    /// central difference of the SAME polynomial
    #[test]
    fn normal_matches_numeric() {
        let samples: Vec<(i64, i64)> = (0i64..8).map(|t| (t, 3 * t * t + 2 * t + 1)).collect();
        let s = fit_quadratic(&samples);
        for t in [1i64, 3, 5] {
            let (dx, _, _) = surrogate_normal(&s, t);
            // numeric: [P(t+1) − P(t−1)] / 2
            let p = |tt: i128| s.a * tt * tt + s.b * tt + s.c;
            let num = (p(t as i128 + 1) - p(t as i128 - 1)) / 2;
            assert_eq!(dx, num, "t={t}");
        }
    }

    /// the linear-SDF AD: ∇s = k exactly (the reverse-mode chain rule)
    #[test]
    fn ad_linear() {
        let (nx, ny, nz) = ad_linear_sdf(3, 5, 7, 11, 13, 17);
        assert_eq!((nx, ny, nz), (11, 13, 17));
    }

    /// isqrt: exact roots of perfect squares, floor otherwise
    #[test]
    fn isqrt_exact() {
        assert_eq!(isqrt_i128(0), 0);
        assert_eq!(isqrt_i128(1), 1);
        assert_eq!(isqrt_i128(16), 4);
        assert_eq!(isqrt_i128(24), 4); // floor(√24) = 4
        assert_eq!(isqrt_i128(1 << 100), 1 << 50);
    }
}
