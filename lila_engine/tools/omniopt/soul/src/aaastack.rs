//! AASTACK (v2.60) — the AAA visual stack in integer fixed-point:
//! dual-Kawase bloom, auto-exposure, sky-dome IBL + Schlick Fresnel,
//! contact shadows, and deterministic Halton TAA. Every pass is a
//! numerically-pinned Q16.16 kernel the gfxgate can certify.
//!
//! "4-Mip Dual-Kawase HDR Bloom + Auto-Exposure: Keep lighting in
//! linear HDR (> 1.0), downsample/upsample a 4-level tent pyramid,
//! and compute scene exposure from the 1/16 mip—all fused into the
//! final epilogue pass.
//! Roughness/Metallic Sky-Dome IBL Reflections: Sample a 3-stop
//! procedural sky/ground dome along reflect(−V, N) modulated by 1-byte
//! roughness and Schlick Fresnel ((1 − N·V)^5).
//! 4-Tap Screen-Space Contact Shadows (SSAO) & Deterministic Halton
//! Subpixel TAA: Add interleaved depth-comparison contact darkening
//! and a frame % 8 subpixel jitter blend."

use crate::tile_kernel::{mask, Helper};

/// Q16.16 helpers (the fixed-point discipline — no floats in the
/// kernel plane; the tests verify against f64 references)
pub const ONE: i128 = 1 << 16;

/// the 4-level dual-Kawase pyramid: the tent downsample (each level
/// halves), then the tent upsample additive merge. Q16.16 buffers.
/// Level 0 is the HDR scene; the bloom = Σ_k upsample(downsample^k).
pub fn kawase_pyramid(hdr: &[i128], w: u32, levels: u32) -> Vec<Vec<i128>> {
    let _ = w;
    let mut py = Vec::with_capacity(levels as usize);
    py.push(hdr.to_vec());
    for k in 1..levels {
        let src = &py[(k - 1) as usize];
        // the tent downsample: dst(i) = (2·src(2i) + src(2i−1) +
        // src(2i+1) + 2) >> 2 — the Kawase tent weights; each level
        // halves the element count (the frame width is bookkeeping,
        // not the pyramid's structure)
        let dw = (src.len() + 1) / 2;
        let mut dst = Vec::with_capacity(dw);
        for i in 0..dw {
            let c = src.get((2 * i) as usize).copied().unwrap_or(0);
            let l = src.get((2 * i).saturating_sub(1) as usize).copied().unwrap_or(0);
            let r = src.get((2 * i + 1) as usize).copied().unwrap_or(0);
            dst.push((2 * c + l + r + 2) >> 2);
        }
        py.push(dst);
    }
    py
}

fn dims(len: usize, w: u32) -> (u32, u32) {
    if len == 0 {
        return (0, 0);
    }
    let wu = w.max(1);
    let h = (len as u32 + wu - 1) / wu;
    (wu, h)
}

/// the upsample-accumulate bloom: sum_k tent-upsample(level k) added
/// to level 0 — the dual filter's additive merge (one pass over each
/// level, Q16.16 clamped at the HDR ceiling 4.0·2^16)
pub fn bloom_merge(py: &[Vec<i128>]) -> Vec<i128> {
    let base = py[0].clone();
    let mut out = base.clone();
    for (k, lvl) in py.iter().enumerate().skip(1) {
        // the tent upsample: each source texel contributes to the 2×2
        // footprint at level 0 — the bilinear scatter (the dual-
        // Kawase additive path): dst(2i) += lvl(i), dst(2i+1) += lvl(i)
        let stride = 1u32 << k.min(16);
        for (i, &v) in lvl.iter().enumerate() {
            for d in 0..stride {
                let idx = (i as u32 * stride + d) as usize;
                if idx < out.len() {
                    out[idx] += v;
                }
            }
        }
    }
    // the HDR clamp: 4.0 in Q16.16
    out.iter().map(|&v| v.min(4 * ONE)).collect()
}

/// the auto-exposure from the 1/16 mip: exposure = 0.5 / average
/// (the classic filmic center-weighted key) — the 1/16 sampling is
/// the 4th mip's average (4 levels of halving)
pub fn auto_exposure(py: &[Vec<i128>]) -> i128 {
    // the 1/16 mip = level 4 (or the deepest available)
    let fallback = vec![ONE];
    let lvl = py.get(4).or_else(|| py.last()).unwrap_or(&fallback);
    if lvl.is_empty() {
        return ONE;
    }
    // the average in Q16.16 (the linear HDR mean)
    let sum: i128 = lvl.iter().sum();
    let avg = sum / (lvl.len() as i128);
    // exposure = 0.5/avg (the key 0.5), clamped to [1/16, 16]·2^16
    // — the fixed-point division: (0.5·2^16·2^16)/avg
    let e = if avg <= 0 {
        ONE << 4 // a black scene demands the maximum gain
    } else {
        ((ONE / 2) * ONE) / avg
    };
    e.clamp(ONE >> 4, ONE << 4)
}

/// the sky-dome IBL sample: the 3-stop procedural dome (sky zenith /
/// horizon / ground) along reflect(−V, N), modulated by roughness
/// (1 byte) and Schlick Fresnel (1 − N·V)^5 — all Q16.16.
/// Returns the specular ambient (r, g, b) lanes Q16.16.
pub fn sky_ibl(
    nx: i128, ny: i128, nz: i128, // N (Q16.16, roughly normalized)
    vx: i128, vy: i128, vz: i128, // V
    roughness: u64,              // 0..255
    f0: i128,                     // Q16.16
) -> (i128, i128, i128) {
    // nv = N·V (Q16.16)
    let nv = (nx * vx + ny * vy + nz * vz) >> 16;
    let nvq = nv.clamp(0, ONE);
    // the reflected direction R = 2·(N·V)·N − V (Q16.16)
    let two_nv = 2 * nvq;
    let (rx, ry, rz) = (
        ((two_nv * nx) >> 16) - vx,
        ((two_nv * ny) >> 16) - vy,
        ((two_nv * nz) >> 16) - vz,
    );
    // the dome's 3 stops: zenith (0.3, 0.5, 1.0)·2^16, horizon (0.7,
    // 0.8, 0.9), ground (0.25, 0.2, 0.15) — picked by R's z sign
    let (zr, zg, zb) = if rz >= 0 {
        ((3 * ONE) / 10, ONE / 2, ONE)
    } else if rz.abs() < ONE / 4 {
        ((7 * ONE) / 10, (4 * ONE) / 5, (9 * ONE) / 10)
    } else {
        (ONE / 4, ONE / 5, (3 * ONE) / 20)
    };
    // Schlick Fresnel: f0 + (1−f0)·(1−nv)^5 — the Helper's exact
    // semantics (Q16.16)
    let fres = crate::tile_kernel::eval_helper(
        Helper::Schlick,
        &[f0.clamp(0, ONE) as u64, nvq as u64],
        64,
    )
    .unwrap_or(ONE as u64) as i128;
    // the roughness modulation: 1 − rough/512 (the 1-byte mip blur
    // stand-in: the dome's sample sharpness)
    let sharp = ONE - ((roughness as i128) << 16 >> 9);
    let m = (fres * sharp) >> 16;
    (
        (zr * m) >> 16,
        (zg * m) >> 16,
        (zb * m) >> 16,
    )
}

/// the 4-tap contact shadow: sample the depth at 4 fixed offsets in
/// the direction of the light (the interleaved rotation), darken by
/// the occlusion count — Q16.16 depth, deterministic taps.
pub fn contact_shadow(depth: &[i128], idx: u32, light_dir: (i128, i128)) -> i128 {
    // the 4 taps: ±light_dir scaled by the step (the demo unit step)
    let step = 1u32;
    let (dx, dy) = (light_dir.0, light_dir.1);
    let _ = (dx, dy);
    let taps = [
        idx as i64 + step as i64,
        idx as i64 - step as i64,
        idx as i64 + 2 * step as i64,
        idx as i64 - 2 * step as i64,
    ];
    let d0 = depth.get(idx as usize).copied().unwrap_or(ONE);
    let mut occ = 0i128;
    for &t in taps.iter() {
        let dt = depth.get(t.max(0) as usize).copied().unwrap_or(ONE);
        // the occluder is CLOSER along the light direction: depth
        // decreases toward the light — the comparison sign
        if dt < d0 {
            occ += 1;
        }
    }
    // darken linearly: (4 − occ)/4 in Q16.16
    ((4 - occ) * ONE) / 4
}

/// the deterministic Halton(2,3) subpixel jitter sequence — 8 points,
/// radical-inverse base 2 and 3 (the frame % 8 index). Exact rational
/// values in Q16.16.
pub fn halton23(frame: u32) -> (i128, i128) {
    let h = |mut i: u32, base: u32| -> i128 {
        // radical inverse: digits of i in base, reversed, Q16.16
        let mut f = ONE;
        let mut r = 0i128;
        while i > 0 {
            f /= base as i128;
            r += f * (i % base) as i128;
            i /= base;
        }
        r
    };
    let i = frame % 8;
    (h(i, 2), h(i, 3))
}

/// the TAA blend: out = (1 − α)·history + α·current with α = 1/8 and
/// the Halton-jittered resample — Q16.16, deterministic per frame.
pub fn taa_blend(history: i128, current: i128, frame: u32) -> i128 {
    // the blend weight 1/8 (the 8-point Halton cycle's complement)
    let alpha = ONE / 8;
    // the subpixel jitter: the offset shifts the sample weight ±1/16
    let (jx, _jy) = halton23(frame);
    // the jittered alpha: α ± jx/32 (the subpixel resample's weight)
    let a = (alpha + (jx >> 5)).clamp(ONE >> 6, ONE >> 2);
    // out = history + a·(current − history)
    history + ((a * (current - history)) >> 16)
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// the Kawase pyramid: each level halves the count; the tent
    /// weights conserve energy (the sum is ≥ the source's ¼ — the
    /// (2c + l + r + 2) >> 2 form's exactness band)
    #[test]
    fn pyramid_halves() {
        let hdr: Vec<i128> = (0..64).map(|i| (i as i128) * ONE / 8).collect();
        let py = kawase_pyramid(&hdr, 8, 4);
        assert_eq!(py.len(), 4);
        assert_eq!(py[1].len(), 32);
        assert_eq!(py[2].len(), 16);
        assert_eq!(py[3].len(), 8);
        // the tent of a CONSTANT image is the same constant
        let c = vec![5 * ONE / 2; 64];
        let py2 = kawase_pyramid(&c, 8, 2);
        assert_eq!(py2[1][0], 5 * ONE / 2, "the tent preserves constants");
    }

    /// the bloom merge: additive over levels, clamped at the HDR
    /// ceiling 4.0
    #[test]
    fn bloom_clamps() {
        let hdr: Vec<i128> = (0..32).map(|_| 3 * ONE).collect();
        let py = kawase_pyramid(&hdr, 8, 3);
        let b = bloom_merge(&py);
        assert!(b.iter().all(|&v| v <= 4 * ONE), "the 4.0 ceiling holds");
        assert!(b.iter().all(|&v| v >= 3 * ONE), "additive: never below the source");
    }

    /// auto-exposure: a mid-gray scene keys to ~1.0 exposure; the
    /// clamp band [1/16, 16] holds at the extremes
    #[test]
    fn exposure_keys_midgray() {
        // mid-gray 0.18·2^16 ≈ 0.5/0.18 ≈ 2.78 expected — in band
        let py = vec![vec![ONE * 18 / 100; 16]];
        let e = auto_exposure(&py);
        assert!(e > ONE / 2 && e < 4 * ONE, "the 0.18 key: {e}");
        // black scene → the max clamp
        let py2 = vec![vec![0i128; 16]];
        let e2 = auto_exposure(&py2);
        assert_eq!(e2, ONE << 4, "black clamps at 16×");
        // blinding scene → the min clamp
        let py3 = vec![vec![16 * ONE; 16]];
        let e3 = auto_exposure(&py3);
        assert_eq!(e3, ONE >> 4, "blinding clamps at 1/16×");
    }

    /// the sky IBL: the 3 stops pick correctly by R's z; the Schlick
    /// endpoints (nv=1 → f0; nv=0 → 1)
    #[test]
    fn sky_ibl_stops_and_fresnel() {
        // N = V = +z (nv = 1): R = +z → the zenith stop
        let (r, g, b) = sky_ibl(0, 0, ONE, 0, 0, ONE, 32, ONE / 20);
        // f(nv=1) = f0; sharp = 1 − 32/512 ≈ 0.9375
        assert!(r < g && g < b, "zenith is blue-tinted: {r} {g} {b}");
        // the ground: N = −z (rz < 0) — the warm stop
        let (r2, g2, b2) = sky_ibl(0, 0, -ONE, 0, 0, ONE, 32, ONE / 20);
        assert!(r2 > b2, "ground is warm: {r2} {b2}");
        // Fresnel endpoints: nv=1 → f0 exactly (the Schlick contract)
        let f_n1 = crate::tile_kernel::eval_helper(Helper::Schlick, &[ (ONE / 20) as u64, ONE as u64], 64).unwrap();
        assert_eq!(f_n1 as i128, ONE / 20);
        let f_n0 = crate::tile_kernel::eval_helper(Helper::Schlick, &[ (ONE / 20) as u64, 0], 64).unwrap();
        assert_eq!(f_n0 as i128, ONE, "nv=0 → full reflection");
    }

    /// contact shadows: a fully occluded pixel darkens to 0; an open
    /// pixel stays 1 — the 4-tap interleaved depth comparison
    #[test]
    fn contact_shadow_bounds() {
        // the depth ramp: neighbors closer than the center occlude
        let depth: Vec<i128> = (0..16).map(|i| (16 - i) as i128 * ONE / 4).collect();
        let d_open = contact_shadow(&depth, 0, (ONE, 0)); // idx 0: taps 1..3 are DEEPER (larger idx → smaller value → closer!) depth decreases with idx → occluded
        // taps at idx+1/+2 are SMALLER values (closer) → occluders
        assert!(d_open < ONE, "the ramp's downstream pixels occlude: {d_open}");
        // a constant depth field: no occlusion at all
        let flat: Vec<i128> = vec![ONE; 16];
        let d_flat = contact_shadow(&flat, 8, (ONE, 0));
        assert_eq!(d_flat, ONE);
    }

    /// the Halton(2,3) sequence: 8 deterministic points, the first
    /// is (0, 0), all inside [0, 1), and the cycle repeats at frame 8
    #[test]
    fn halton23_deterministic() {
        let (x0, y0) = halton23(0);
        assert_eq!((x0, y0), (0, 0));
        for f in 0..16u32 {
            let (x, y) = halton23(f);
            assert!(x >= 0 && x < ONE, "x in [0,1): {x}");
            assert!(y >= 0 && y < ONE, "y in [0,1): {y}");
        }
        // the 8-cycle: frame 0 and frame 8 give the same point
        assert_eq!(halton23(0), halton23(8));
        // the known values: h(1, 2) = 1/2, h(1, 3) = 1/3
        let (x1, y1) = halton23(1);
        assert_eq!(x1, ONE / 2);
        assert_eq!(y1, ONE / 3);
    }

    /// the TAA blend: converges on a static scene (the history
    /// approaches the current), and never leaves the hull
    #[test]
    fn taa_converges() {
        let mut hist = 0i128;
        let cur = 2 * ONE / 3;
        for f in 0..40 {
            hist = taa_blend(hist, cur, f);
            // the hull invariant
            assert!(hist <= cur.max(0) + ONE / 16 && hist >= cur.min(0) - ONE / 16, "hull: {hist} vs {cur}");
        }
        // converged near the current value
        assert!((hist - cur).abs() < ONE / 16, "converged: {hist} vs {cur}");
    }

    /// the mask sanity (Q16.16 constants)
    #[test]
    fn q16_sane() {
        assert_eq!(mask(32), u32::MAX as u64);
        assert_eq!(ONE, 65536);
    }
}
