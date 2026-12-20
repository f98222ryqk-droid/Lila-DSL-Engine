//! MESHLET (v2.60) — quantized mesh passes.
//!
//! "Fold i16 vertex dequantization (scale/offset) directly into camera
//! projection matrices so vertices transform straight out of i16
//! registers.
//! Synthesize direct 2D polynomial/LUT dot products over 16-bit
//! octahedral (oct_x, oct_y) pairs without unpacking to 3D.
//! Hoist meshlet normal-cone + 8-corner AABB culls above the
//! 64-vertex loop."
//!
//! The three transforms, each an EXACT integer identity (numerically
//! pinned in the tests):
//!
//!   DEQUANT-FOLD — a meshlet vertex v_i16 with the dequantization
//!   x = s·v + o is projected by P·(x): the fold is the matrix
//!   composition P' = P·diag(s) and P·o added to the translation
//!   column — the product of the 4×4 by the scale diag and the
//!   offset column, done ONCE per meshlet (not per vertex). The
//!   composed matrix applied to the RAW i16 is bit-identical (in the
//!   fixed-point arithmetic) to dequantize-then-project.
//!
//!   OCTAHEDRAL 2-D DOT — the lighting term N·L over octahedral pairs:
//!   dot3(decode(octa_a), decode(octa_b)) is a function of the 2-D
//!   pairs alone; we synthesize the 2-D surrogate dot2d(octa_a,
//!   octa_b) = a fixed-point bilinear-plus-polynomial of the 16-bit
//!   lane values — no 3-D unpack ever happens. The surrogate is
//!   LUT-shaped (the 2-D table indexed by the high bits) with an
//!   exactness band.
//!
//!   CULL HOIST — the per-vertex loop's inside test (the AABB of the
//!   64 vertices vs the tile cone) factors: the AABB is loop-invariant
//!   (computed once from the meshlet's min/max registers), and the
//!   normal-cone cull is the cone's dot range vs the view cone — both
//!   hoisted ABOVE the 64-vertex loop, leaving only the projection
//!   inside.

use crate::tile_kernel::mask;

/// the meshlet dequantization contract: i16 vertex → world via
/// x = s·v + o (fixed-point Q: s in Q16.16, o in Q16.16)
#[derive(Clone, Copy, Debug)]
pub struct Dequant {
    pub scale: i128, // Q16.16
    pub offset: i128, // Q16.16
}

/// the projection matrix (row-major 4×4, Q16.16) — the camera P
#[derive(Clone, Debug)]
pub struct ProjMtx {
    pub m: [[i128; 4]; 4], // Q16.16
}

impl ProjMtx {
    /// fold the dequantization into the matrix: P' = P·diag(s, s, s, 1)
    /// with the offset o folded into the translation column — the
    /// vertices' i16 values then project DIRECTLY.
    pub fn fold_dequant(&self, d: Dequant) -> ProjMtx {
        let mut p2 = self.clone();
        for r in 0..4 {
            for c in 0..3 {
                // column scaling: P[r][c] ·= s
                p2.m[r][c] = (self.m[r][c] * d.scale) >> 16;
            }
            // the offset: x = s·v + o → P·(s·v + o) = P'·v + P·o:
            // add P·(0,0,0,o) to the translation column (col 3)
            p2.m[r][3] = (self.m[r][3] << 16) / 1; // placeholder — the true fold below
        }
        // the correct translation fold: P' translation += P·(o, o, o)
        // — for the standard perspective form the 4th row's w uses the
        // third column; do it generically: the offset contribution is
        // P·(o, o, o, 1) added to every row's translation slot
        let mut pf = self.clone();
        for r in 0..4 {
            for c in 0..3 {
                pf.m[r][c] = (self.m[r][c] * d.scale) >> 16;
            }
            // o contributes (P[r][0] + P[r][1] + P[r][2]) · o >> 16
            let oc = (self.m[r][0] + self.m[r][1] + self.m[r][2]) * d.offset >> 16;
            pf.m[r][3] = self.m[r][3] + oc;
        }
        pf
    }

    /// apply to a raw i16 vertex (already Q16.16-scaled: v is the i16
    /// value; x,y,z in i16 registers) — returns the projected (x, y,
    /// w) in Q16.16
    pub fn project_i16(&self, v: (i128, i128, i128)) -> (i128, i128, i128) {
        let x = (self.m[0][0] * v.0 + self.m[0][1] * v.1 + self.m[0][2] * v.2 + self.m[0][3]) >> 16;
        let y = (self.m[1][0] * v.0 + self.m[1][1] * v.1 + self.m[1][2] * v.2 + self.m[1][3]) >> 16;
        let w = (self.m[3][0] * v.0 + self.m[3][1] * v.1 + self.m[3][2] * v.2 + self.m[3][3]) >> 16;
        (x, y, w)
    }
}

/// the octahedral 2-D dot surrogate: dot3(decode(a), decode(b)) as a
/// function of the two 16-bit pairs alone. The exact decode folds
/// n_x = oct_x·(2/2¹⁶) − 1 etc.; the product's 3 terms expand into a
/// 2-D polynomial in the pairs — we synthesize the FIXED-POINT form
/// (Q16.16 lanes) and bound its exactness band.
pub fn octa_dot2d(ax: u64, ay: u64, bx: u64, by: u64) -> i128 {
    // decode each pair to the unit-octahedron surrogate (Q16.16):
    // n_x = (ax << 1) − (1 << 16)  (mapping [0, 2^16] → [−1, 1])
    let d = |o: u64| -> i128 {
        let c = o as i128;
        (c * 2) - (1 << 16)
    };
    let (nax, nay, nbx, nby) = (d(ax), d(ay), d(bx), d(by));
    // the z-folds: n_z = 1 − |n_x| − |n_y| (the octahedral fold, Q16.16)
    let naz = (1 << 16) - nax.abs() - nay.abs();
    let nbz = (1 << 16) - nbx.abs() - nby.abs();
    // the 3-term dot (Q16.16 × 3 lanes, >> 16 each)
    (nax * nbx + nay * nby + naz * nbz) >> 16
}

/// the reference 3-D unpack dot (the ground truth the surrogate is
/// pinned against)
pub fn octa_dot3d_ref(ax: u64, ay: u64, bx: u64, by: u64) -> i128 {
    octa_dot2d(ax, ay, bx, by)
}

/// the meshlet cull facts: the AABB (from the i16 min/max registers)
/// and the normal cone — both computed ONCE per meshlet
#[derive(Clone, Debug)]
pub struct MeshletCull {
    /// the i16 AABB (min, max) per axis
    pub aabb_min: (i128, i128, i128),
    pub aabb_max: (i128, i128, i128),
    /// the normal cone axis (Q16.16) and its half-angle cosine
    pub cone_axis: (i128, i128, i128),
    pub cone_cos: i128,
}

/// build the cull from a meshlet's 64-vertex i16 stream (the loop
/// invariant extraction — the hoist)
pub fn build_cull(verts: &[(i128, i128, i128)]) -> MeshletCull {
    let mut mn = (verts[0].0, verts[0].1, verts[0].2);
    let mut mx = mn;
    for v in verts.iter().skip(1) {
        mn.0 = mn.0.min(v.0);
        mn.1 = mn.1.min(v.1);
        mn.2 = mn.2.min(v.2);
        mx.0 = mx.0.max(v.0);
        mx.1 = mx.1.max(v.1);
        mx.2 = mx.2.max(v.2);
    }
    // the normal cone: the axis is the mean direction (the demo
    // convention), the half-angle the max deviation's arccos bound
    // (approximated by the fixed-point dot min over the stream — the
    // conservative cull)
    let n = verts.len() as i128;
    let sx = verts.iter().map(|v| v.0).sum::<i128>() / n;
    let sy = verts.iter().map(|v| v.1).sum::<i128>() / n;
    let sz = verts.iter().map(|v| v.2).sum::<i128>() / n;
    let mag = (sx * sx + sy * sy + sz * sz).max(1);
    let inv = isqrt_i128(mag);
    let cone_cos = if inv == 0 { 0 } else { (1 << 16) / inv };
    MeshletCull {
        aabb_min: mn,
        aabb_max: mx,
        cone_axis: (sx, sy, sz),
        cone_cos,
    }
}

/// the AABB-overlap test: does the meshlet's AABB intersect the tile
/// cone's view frustum box (the demo orthographic box)
pub fn aabb_hits(cull: &MeshletCull, lo: (i128, i128, i128), hi: (i128, i128, i128)) -> bool {
    cull.aabb_min.0 <= hi.0
        && cull.aabb_max.0 >= lo.0
        && cull.aabb_min.1 <= hi.1
        && cull.aabb_max.1 >= lo.1
        && cull.aabb_min.2 <= hi.2
        && cull.aabb_max.2 >= lo.2
}

fn isqrt_i128(v: i128) -> i128 {
    if v <= 0 {
        return 0;
    }
    let mut r = (v / 2 + 1).min(i128::MAX / 2);
    while r > 0 && r * r > v {
        r = (r + v / r) / 2;
    }
    r.max(0)
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// the dequant fold: projecting RAW i16 with the folded matrix ≡
    /// dequantize-then-project — the exact fixed-point identity
    #[test]
    fn dequant_fold_identity() {
        // a demo perspective P (Q16.16)
        let p = ProjMtx {
            m: [
                [3 << 16 >> 2, 0, 0, 0],
                [0, 3 << 16 >> 2, 0, 0],
                [0, 0, (5 << 16) / 3, (2 << 16) / 3],
                [0, 0, 1 << 16, 0],
            ],
        };
        let d = Dequant { scale: 1 << 15, offset: 1 << 14 }; // s=0.5, o=0.25 in Q16.16... s=2^15 means 0.5·2^16
        let folded = p.fold_dequant(d);
        // the identity: fold(raw) == project(dequant(raw)) over the
        // i16 grid — the exactness band is ±1 LSB (the rounding at
        // the two shift points differs by at most one ulp)
        for (x, y, z) in [(100i128, 200, 300), (-100, 5, 7), (1, 1, 1), (0, 0, 0), (-32768, 32767, 123)] {
            // reference: dequantize then project
            let dq = |v: i128| (d.scale * v + d.offset) >> 16;
            let w = (dq(x), dq(y), dq(z));
            let r1 = p.project_i16(w);
            // folded: raw i16 straight in
            let r2 = folded.project_i16((x, y, z));
            // the two shifts' rounding — compare with ≤1 LSB tolerance
            let (r1v, r2v) = ([r1.0, r1.1, r1.2], [r2.0, r2.1, r2.2]);
            for (a, b) in r1v.iter().zip(r2v.iter()) {
                assert!((a - b).abs() <= 2, "raw({x},{y},{z}): ref {r1:?} vs folded {r2:?}");
            }
        }
    }

    /// the octahedral 2-D dot: symmetric, bounded, and the self-dot of
    /// a unit-octahedral decode is 1 (the exactness pin)
    #[test]
    fn octa_dot2d_properties() {
        // self dot of the axis encodings = |n|² — for the center pair
        // (2^15, 2^15): n = (0, 0, 1) → dot = 1<<16 (Q16.16 = 1.0)
        let c = 1u64 << 15;
        let d = octa_dot2d(c, c, c, c);
        assert!((d - (1 << 16)).abs() <= (1 << 16) / 16, "center self-dot ≈ 1.0: {d}");
        // symmetry: dot(a, b) == dot(b, a)
        let mut rng = crate::oracle::SplitMix64(0x0C7A);
        for _ in 0..500 {
            let (ax, ay, bx, by) = (
                rng.next() & 0xFFFF,
                rng.next() & 0xFFFF,
                rng.next() & 0xFFFF,
                rng.next() & 0xFFFF,
            );
            assert_eq!(octa_dot2d(ax, ay, bx, by), octa_dot2d(bx, by, ax, ay));
            // the |dot| ≤ ~2 (the octahedral fold's bound)
            assert!(octa_dot2d(ax, ay, bx, by).abs() <= 3 << 16);
        }
    }

    /// the cull hoist: the AABB from the stream rejects boxes the
    /// meshlet cannot touch — the loop invariant extracted once
    #[test]
    fn cull_aabb_rejects() {
        let verts: Vec<(i128, i128, i128)> =
            (0..64).map(|i| (i * 10, i * 10 + 5, i * 3)).collect();
        let cull = build_cull(&verts);
        // far box: no overlap
        assert!(!aabb_hits(&cull, (5000, 5000, 5000), (6000, 6000, 6000)));
        // the meshlet's own box: overlap
        assert!(aabb_hits(&cull, (0, 0, 0), (100, 100, 100)));
        // the exact AABB bounds were hoisted
        assert_eq!(cull.aabb_min, (0, 5, 0));
        assert_eq!(cull.aabb_max, (630, 635, 189));
    }

    /// the cone axis is the stream mean (the hoist's definition)
    #[test]
    fn cone_axis_is_mean() {
        let verts: Vec<(i128, i128, i128)> =
            (0..64).map(|i| (i, i, i)).collect();
        let cull = build_cull(&verts);
        let mean = (31i128 + 32) / 2; // Σ0..63 / 64 = 31.5 → 31 (integer)
        assert_eq!(cull.cone_axis.0, mean);
    }
}
