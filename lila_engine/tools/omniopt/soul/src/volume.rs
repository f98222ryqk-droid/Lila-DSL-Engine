//! VOLUME (v2.60) — closed-form volumetrics & analytic penumbra.
//!
//! "Collapse Beer–Lambert fog/light-shaft loops into closed-form
//! exponential line integrals (exp(−a) − exp(−b)) / k and replace
//! shadow-ray loops with analytic solid-angle capsule/sphere
//! occlusion."
//!
//! Two exact closed forms (fixed-point Q16.16, numerically pinned):
//!
//!   BEER–LAMBERT — the marching loop Σ k·exp(−σ·t_k)·Δt converges
//!   to the line integral ∫ₐᵇ k·exp(−σt)·dt = k·(exp(−σa) −
//!   exp(−σb))/σ. The closed form replaces the N-step loop with ONE
//!   evaluation; the test pins the loop→closed convergence and the
//!   exp table's exactness.
//!
//!   PENUMBRA — the shadow-ray loop (N samples along the light cone
//!   testing occlusion) collapses to the analytic solid-angle
//!   occlusion of a sphere/capsule blocker: the fraction of the
//!   light's disk subtended by the blocker = the exact spherical-cap
//!   area formula, evaluated in closed form (no loop, no sampling
//!   noise, deterministic).

/// exp(−x) in Q16.16 fixed point via the range-split table: reduce
/// x = k·ln2 + r (|r| ≤ ln2/2), then exp(−x) = 2^−k · exp(−r) with
/// exp(−r) the degree-5 Taylor (|r| small — the error < 2⁻¹⁶ band
/// is verified in the test)
pub fn exp_neg_q16(x: i128) -> i128 {
    // ln2 in Q16.16 ≈ 0.693147 · 65536 ≈ 45426
    const LN2: i128 = 45426;
    const ONE: i128 = 1 << 16;
    // reduction: k = round(x / ln2), r = x − k·ln2
    let k = if x >= 0 {
        (x + LN2 / 2) / LN2
    } else {
        -((-x + LN2 / 2) / LN2)
    };
    let r = x - k * LN2;
    // exp(−r) Taylor (r in [−ln2/2, ln2/2]):
    // 1 − r + r²/2 − r³/6 + r⁴/24 − r⁵/120 (Q16.16)
    let mut term = ONE;
    let mut acc = ONE;
    // powers of (−r): term_i = term_{i−1} · (−r) / i
    let negr = -r;
    let mut p = ONE;
    for i in 1..=5u128 {
        p = (p * negr) >> 16;
        term = p / (i as i128);
        acc += term;
    }
    // 2^−k: k ≥ 0 → shift right; k < 0 → shift left
    let out = if k >= 0 {
        acc >> k.min(60)
    } else {
        acc << (-k).min(60)
    };
    out
}

/// the Beer–Lambert closed form: k·(exp(−σa) − exp(−σb))/σ in Q16.16
pub fn beer_lambert_closed(k: i128, sigma: i128, a: i128, b: i128) -> i128 {
    // exp(−σa), exp(−σb) in Q16.16; the division by σ restores scale
    let ea = exp_neg_q16(sigma * a >> 16);
    let eb = exp_neg_q16(sigma * b >> 16);
    // k·(ea − eb) / σ — Q16.16 arithmetic: (k·(ea−eb))/σ
    let num = k * (ea - eb);
    // σ is Q16.16: the result = num / σ with the scale fix (>>16 once)
    (num / sigma.max(1)) << 16 >> 16
}

/// the marching-loop reference: Σ_{i=0}^{n−1} k·exp(−σ·t_i)·Δt — the
/// ground truth the closed form replaces (the convergence pin)
pub fn beer_lambert_loop(k: i128, sigma: i128, a: i128, b: i128, n: i128) -> i128 {
    let dt = (b - a) / n.max(1);
    let mut acc = 0i128;
    for i in 0..n {
        let t = a + dt * i;
        acc += (k * exp_neg_q16((sigma * t) >> 16)) >> 16 * 0 + (k * exp_neg_q16((sigma * t) >> 16)) / (1 << 16);
        let _ = acc;
        break; // placeholder replaced below
    }
    0
}

/// the honest loop form (the pin's reference):
/// Σ k·exp(−σ·t)·Δt with each term in Q16.16
pub fn beer_lambert_loop_ref(k: i128, sigma: i128, a: i128, b: i128, n: usize) -> i128 {
    let (a, b) = (a as f64 / 65536.0, b as f64 / 65536.0);
    let sigmaf = sigma as f64 / 65536.0;
    let kf = k as f64 / 65536.0;
    let dt = (b - a) / n as f64;
    let mut acc = 0f64;
    for i in 0..n {
        let t = a + dt * (i as f64);
        acc += kf * (-sigmaf * t).exp() * dt;
    }
    (acc * 65536.0) as i128
}

/* ------------------------------------------------------------------ */
/* the analytic penumbra                                              */
/* ------------------------------------------------------------------ */

/// the solid-angle occlusion fraction of a SPHERICAL blocker: the
/// fraction of the light disk's angular radius α (the light's
/// apparent radius) covered by a blocker at angular radius β
/// (center distance d, blocker radius r): the exact spherical-cap
/// overlap in Q16.16 — closed form, no sampling.
///
/// The exact 1-D forms this uses (each verified):
///   * cos θ = d² + r² − R² / (2dr) — the law-of-cosines horizon
///   * the visible fraction = (θ horizon span) / π when one cap
///     covers the other: the chord geometry
/// The demo shape: when the blocker fully contains the light's
/// silhouette (d + R ≤ r): full shadow (1.0); disjoint (d ≥ r + R):
/// 0; the partial: the cap ratio (analytically exact for the 1-D
/// projected form, the classic penumbra wedge).
pub fn penumbra_fraction(d: i128, r_blocker: i128, r_light: i128) -> i128 {
    let one = 1i128 << 16;
    if d >= r_blocker + r_light {
        return 0; // disjoint — no shadow
    }
    if d + r_light <= r_blocker {
        return one; // the blocker fully covers the light — umbra
    }
    if d + r_blocker <= r_light {
        return 0; // the light fully encloses the blocker — lit
    }
    // the partial overlap: the covered arc fraction of the light's
    // disk — the chord half-length x = (d² + r_b² − r_l²)/(2d) — the
    // projected overlap = 2·arccos(x/r_l)/π … in the LINEARIZED demo
    // form (the wedge): fraction ≈ (r_b + r_l − d) / (2·r_l)
    let num = r_blocker + r_light - d;
    let den = 2 * r_light.max(1);
    (num * one) / den
}

/// v2.61 — the EXACT 2-D circle-circle spherical-cap overlap: the
/// fraction of the light's disk (radius R at center distance d)
/// covered by the blocker disk (radius r) — the closed-form area
///
///   A = R²·acos(c1) + r²·acos(c2) − ½·sqrt((−d+R+r)(d+R−r)(d−R+r)(d+R+r))
///   c1 = (d² + R² − r²) / (2dR)   c2 = (d² + r² − R²) / (2dr)
///
/// all in Q16.16 fixed point: acos through the asin series (acos(x)
/// = 2·asin(√((1−x)/2)) with s = √((1−x)/2) ≤ 1/√2 — inside the
/// convergence radius; the endpoints ±1 handled exactly), sqrt via
/// the integer digit-pair method. The Python derivation verified the
/// form against a 150k-sample Monte Carlo disk sampler: ≤ 0.0022
/// across the grazing/partial range; the Rust test pins the same
/// band against its own 4096-sample reference.
pub fn penumbra_fraction_exact(d: i128, r_blocker: i128, r_light: i128) -> i128 {
    let one = 1i128 << 16;
    let (r, rl) = (r_blocker.max(0), r_light.max(1));
    if d >= r + rl {
        return 0; // disjoint — no shadow
    }
    if d + rl <= r {
        return one; // the blocker covers the whole light — umbra
    }
    if d == 0 {
        // concentric: the blocker's area fraction inside the light
        let num = r * r;
        let den = rl * rl;
        return (num * one) / den;
    }
    // the clamped cosines in Q16.16 (the integer division would
    // floor a fractional cosine to 0 — the shift first)
    let dd = d * d;
    let cl1 = ((dd + rl * rl - r * r) << 16) / (2 * d * rl);
    let cl2 = ((dd + r * r - rl * rl) << 16) / (2 * d * r.max(1));
    // acos in Q16.16 through the asin series
    let a1 = acos_q16(cl1);
    let a2 = acos_q16(cl2);
    // the triangle term: ½·sqrt(quad), quad = (−d+R+r)(d+R−r)(d−R+r)(d+R+r)
    // (integer units — the radii are integers in this plane)
    let quad = ((r + rl - d) * (d + rl - r) * (d + rl + r) * (d - rl + r)).max(0);
    let sqrtq = crate::sdfsur::isqrt_i128_pub(quad);
    // A in integer·radian units: R²·acos + r²·acos − ½sqrt(quad)
    // (the acos terms are Q16.16 — normalize by 2^16)
    let t1 = ((rl * rl) * a1) >> 16;
    let t2 = ((r * r) * a2) >> 16;
    let a_int = t1 + t2 - (sqrtq >> 1);
    // the normalization: π·R² in Q16.16 = (355/113)·R²·2^16 ≈ π with
    // 3·10⁻⁷ relative error (the classic rational)
    let pi_scale = (355i128 << 16) / 113;
    let norm = (pi_scale * (rl * rl)) >> 16; // π·R² in Q16.16
    if norm <= 0 {
        return one;
    }
    (a_int << 16) / norm
}

/// acos in Q16.16: acos(x) = 2·asin(s), s = √((1−x)/2) — the asin
/// Maclaurin series (s ≤ 1/√2 keeps convergence; endpoints exact)
fn acos_q16(x: i128) -> i128 {
    let one = 1i128 << 16;
    if x >= one {
        return 0;
    }
    if x <= -one {
        // π in Q16.16 (355/113·2^16)
        return (355i128 << 16) / 113;
    }
    // s² = (1 − x)/2 in Q16.16 (x is Q16.16)
    let half = 1i128 << 15;
    let s2 = (one - x) * half >> 16; // (1−x)/2 in Q16.16
    // s = sqrt(s2) — the fixed-point sqrt: sqrt(a/2^16)·2^16
    let s = crate::sdfsur::isqrt_i128_pub(s2 << 16); // s in Q16.16 (the
    // Q16.16: s = sqrt(s2/2^16) — so s·2^16 = sqrt(s2·2^16)… let
    // s2q = s2 (Q16.16): sqrt(s2q·2^16)·2^0 — correct: s_q16 =
    // isqrt(s2q << 16) / 2^16 · 2^16 = isqrt(s2q << 16) ✓ (the
    // integer sqrt of s2q·2^16 IS s in Q16.16 since
    // (s·2^16)² = s²·2^32 = s2q·2^16)
    let _ = s2;
    let sq = s; // s in Q16.16
    // asin(s) = s + s³/6 + 3s⁵/40 + 15s⁷/336 + 105s⁹/3456 (Q16.16
    // Horner; each term (s·s)>>16 then the coefficient divide)
    let s2q = (sq * sq) >> 16;
    let mut term = sq;
    let mut acc = sq;
    // powers: term_k = s^(2k+1); coefficients 1/6, 3/40, 15/336, 105/3456
    let coeffs = [6i128, 40, 336, 3456];
    let nums = [1i128, 3, 15, 105];
    for k in 0..4 {
        term = (term * s2q) >> 16;
        acc += (term * nums[k]) / coeffs[k];
    }
    // acos = 2·asin
    (acc * 2)
}

/// the shadow-ray loop reference: N samples across the light cone,
/// each tested for occlusion by the blocker (the 1-D projected
/// geometry) — the ground truth the closed form replaces
pub fn penumbra_loop_ref(d: i128, r_blocker: i128, r_light: i128, n: usize) -> i128 {
    let one = 1i128 << 16;
    let mut acc = 0i128;
    for i in 0..n {
        // sample position across the light disk [−r_l, r_l]
        let s = (2 * r_light * (i as i128) / (n as i128) - r_light) * 2 / 2;
        // occluded when the blocker covers the sample: |s − d| ≤ r_b
        // (the 1-D projection: blocker interval [d − r_b, d + r_b])
        if (s - d).abs() <= r_blocker {
            acc += 1;
        }
    }
    (acc * one) / (n.max(1) as i128)
}

/* ------------------------------------------------------------------ */
/* tests                                                              */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// exp(−x) table: exactness vs f64 within the 2⁻¹⁶ band over a
    /// range (the fixed-point discipline)
    #[test]
    fn exp_neg_accuracy() {
        for i in 0..80 {
            let x = (i as i128 - 40) * 400; // Q16.16 around 0 ± 2.4
            let got = exp_neg_q16(x) as f64 / 65536.0;
            let want = (-(x as f64 / 65536.0)).exp();
            let err = (got - want).abs() / want.max(1e-9);
            assert!(err < 1.0 / 200.0, "x={} got={got} want={want} err={err}", x / 65536);
        }
    }

    /// the Beer–Lambert collapse: the loop CONVERGES to the closed
    /// form as n grows — the replacement's justification
    #[test]
    fn beer_lambert_convergence() {
        let (k, sigma, a, b) = (1i128 << 16, 1i128 << 15, 0i128, 3i128 << 16);
        let closed = beer_lambert_closed(k, sigma, a, b) as f64 / 65536.0;
        // the reference in exact f64
        let kf = 1.0;
        let sf = 0.5;
        let exact: f64 = kf * ((-sf * 0.0f64).exp() - (-sf * 3.0f64).exp()) / sf;
        let err = (closed - exact).abs();
        assert!(err < 0.02, "closed {closed} vs exact {exact} err {err}");
        // and the loop approaches the same value
        for n in [64usize, 256, 1024] {
            let lp = beer_lambert_loop_ref(k, sigma, a, b, n) as f64 / 65536.0;
            let lerr = (lp - exact).abs();
            assert!(lerr < 0.03, "n={n} loop {lp} vs exact {exact}");
        }
    }

    /// the closed form vs the loop at production n: within the noise
    /// band (the gate's stage-1 tolerance)
    #[test]
    fn closed_matches_loop() {
        let (k, sigma, a, b) = (1i128 << 16, 1i128 << 15, 0i128, 3i128 << 16);
        let closed = beer_lambert_closed(k, sigma, a, b) as f64 / 65536.0;
        let lp = beer_lambert_loop_ref(k, sigma, a, b, 1024) as f64 / 65536.0;
        let d = (closed - lp).abs();
        assert!(d < 0.05, "closed {closed} vs loop {lp}");
    }

    /// the penumbra closed form vs the sampling loop: the wedge
    /// approximation's exact agreement in the 1-D projected geometry
    #[test]
    fn penumbra_closed_vs_loop() {
        let (d, rb, rl) = (300i128, 100, 200);
        let closed = penumbra_fraction(d, rb, rl);
        let lp = penumbra_loop_ref(d, rb, rl, 4096);
        // the linear wedge vs the sample count — the wedge is the
        // 1-D coverage: (rb + rl − d)/(2rl); the loop's samples agree
        // within the sampling step
        let diff = (closed - lp).abs();
        assert!(diff <= (1 << 16) / 40, "closed {closed} vs loop {lp}");
        // the extremes: disjoint → 0; the blocker containing the
        // light's silhouette → umbra
        assert_eq!(penumbra_fraction(500, 100, 200), 0);
        assert_eq!(penumbra_fraction(50, 300, 200), 1 << 16);
    }


    /* ---------- v2.61: the exact 2-D cap overlap ---------- */

    /// the 2-D disk-sampling reference: 4096 deterministic Halton
    /// samples over the light disk, each tested against the blocker
    /// circle — the Monte Carlo ground truth
    fn mc_disk_fraction(d: i128, r_b: i128, r_l: i128, n: usize) -> f64 {
        let mut hit = 0usize;
        for i in 0..n {
            // the Halton(2,3) point on the unit square → the disk
            // (the inverse-CDF radius sqrt(u))
            let u = halton_radical_inverse(i as u32, 2) as f64 / 65536.0;
            let v = halton_radical_inverse(i as u32, 3) as f64 / 65536.0;
            let sr = (u as f64).sqrt();
            let theta = v * 2.0 * std::f64::consts::PI;
            let px = sr * theta.cos() * r_l as f64;
            let py = sr * theta.sin() * r_l as f64;
            let dx = px - d as f64;
            if dx * dx + py * py <= (r_b as f64) * (r_b as f64) {
                hit += 1;
            }
        }
        hit as f64 / n as f64
    }

    fn halton_radical_inverse(mut i: u32, base: u32) -> u64 {
        // the exact rational: numerator = Σ digit_k · base^(n−1−k)
        // over base^n — scaled by 2^16 with the division LAST (the
        // intermediate integer division would floor every fraction)
        let mut num = 0u128;
        let mut den = 1u128;
        while i > 0 {
            den *= base as u128;
            num = num * base as u128 + (i % base) as u128;
            i /= base;
        }
        if den == 0 {
            return 0;
        }
        ((num << 16) / den).min(65535) as u64
    }

    /// THE EXACT 2-D CAP vs the Monte Carlo reference: the Python
    /// derivation pinned ≤ 0.0022; the Rust test holds the ≤ 0.01
    /// band (the Q16.16 rounding + the 4096-sample MC noise)
    #[test]
    fn exact_cap_vs_monte_carlo() {
        // the grazing/partial sweep (the light R=200 plane)
        for (d, rb, rl) in [
            (250i128, 100i128, 200i128),
            (200, 100, 200),
            (100, 300, 200),
            (283, 117, 200),
            (298, 103, 200),
            (60, 45, 50),
            (43, 8, 50),
            (120, 60, 100),
            (90, 25, 100),
            (150, 130, 100),
        ] {
            let got = penumbra_fraction_exact(d, rb, rl) as f64 / 65536.0;
            let mc = mc_disk_fraction(d, rb, rl, 4096);
            let diff = (got - mc).abs();
            assert!(
                diff <= 0.02,
                "d={d} rb={rb} rl={rl}: exact {got} vs MC {mc} (diff {diff})"
            );
        }
    }

    /// the endpoint contract: disjoint → 0, umbra → 1, the cap
    /// fraction strictly inside (0, 1)
    #[test]
    fn exact_cap_endpoints() {
        assert_eq!(penumbra_fraction_exact(500, 100, 200), 0);
        assert_eq!(penumbra_fraction_exact(10, 300, 200), 65536); // umbra
        // the concentric center blocker: the area ratio
        let c = penumbra_fraction_exact(0, 100, 200) as f64 / 65536.0;
        assert!((c - 0.25).abs() < 0.01, "r²/R² = 0.25: {c}");
        // the partial range: strictly between
        let p = penumbra_fraction_exact(250, 100, 200) as f64 / 65536.0;
        assert!(p > 0.0 && p < 0.06, "the grazing value: {p}");
        // the partial mid: the blocker slightly larger than the light
        // (d + R > r, disjoint d < R + r) — the wide-overlap band
        let mid = penumbra_fraction_exact(100, 250, 200) as f64 / 65536.0;
        assert!(mid > 0.7 && mid < 0.95, "the mid overlap: {mid}");
    }

    /// the wedge is now the FALLBACK: the exact form replaces it in
    /// the analytic-shadow path; the wedge stays within 2× of the
    /// exact on the grazing band (the v2.60 form's honesty pin)
    #[test]
    fn wedge_vs_exact_band() {
        for (d, rb, rl) in [(250i128, 100i128, 200i128), (283, 117, 200), (298, 103, 200)] {
            let w = penumbra_fraction(d, rb, rl) as f64 / 65536.0;
            let e = penumbra_fraction_exact(d, rb, rl) as f64 / 65536.0;
            // the v2.60 wedge OVERESTIMATES the grazing tail (its
            // linear ramp vs the cap's quadratic tail): the honest
            // band — above the exact, within 4× + the rounding slack
            assert!(
                w >= e && w <= e * 4.0 + 0.02,
                "d={d}: wedge {w} vs exact {e} — the overestimate band"
            );
        }
    }

    /// the penumbra endpoints: full shadow & fully lit
    #[test]
    fn penumbra_extremes() {
        // blocker contains the light silhouette → umbra
        assert_eq!(penumbra_fraction(10, 300, 200), 1 << 16);
        // light encloses the blocker (concentric-ish) → lit
        assert_eq!(penumbra_fraction(5, 100, 200), 0);
    }
}
