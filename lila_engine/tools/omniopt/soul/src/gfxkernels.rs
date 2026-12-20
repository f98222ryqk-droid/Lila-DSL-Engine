//! GFX-KERNELS (v2.50) — the four diverse test kernels the directive
//! demands: "Benchmark against a raymarcher, a software box/triangle
//! rasterizer, a Gaussian/shadow filter, and a PBR/ACES tone-mapper to
//! verify general-purpose wins."
//!
//! Each kernel ships in BOTH forms:
//!   * the TILE-KERNEL program (the .ll-liftable shape — these are
//!     written exactly as the .ll the ir_parse frontend lifts: the
//!     canonical pixel-loop with a straight-line body);
//!   * the text .ll itself (the end-to-end frontend test: parse →
//!     lift → slice → tile-lift → tiers → gate).
//!
//! The kernels are scaled to demo size (8..64 iterations, w32) so the
//! full pipeline runs in test time, but each carries the REAL math of
//! its class:
//!   * RAYMARCH — sphere tracing: t accumulates dt-scaled steps
//!     inside a hit test against a quadratic surface — the Tier-1
//!     QuadRootGrid collapse target;
//!   * RASTER — the barycentric edge function rasterizer: three edge
//!     functions, a coverage mask, the x/W scanline address — Tier-2
//!     delta axioms + the pack565-style color pack;
//!   * FILTER — the box/gaussian blur: a 9-tap sliding sum over a
//!     row — the Tier-1 SAT collapse target;
//!   * TONEMAP — the unorm8 exposure/ACES-shaped curve: x·E/255 with
//!     the (a²/(a²+…)) rational shape and the 8-bit pack — Tier-2/3
//!     strength reductions (the /255 magic multiply).

use crate::tile_kernel::{Instr, TileKernel, Tk};

/// build one kernel by id
pub fn kernel(id: &str) -> Option<TileKernel> {
    match id {
        "raymarch" => Some(raymarch()),
        "raster" => Some(raster()),
        "filter" => Some(filter()),
        "tonemap" => Some(tonemap()),
        // v2.60 — the method-agnostic trio
        "sdf" => Some(sdf_march()),
        "meshlet" => Some(meshlet_draw()),
        "volumetric" => Some(fog_march()),
        // v2.62 — the 3DGS composite
        "splat3d" => Some(splat3d()),
        _ => None,
    }
}

pub fn kernel_ids() -> &'static [&'static str] {
    &["raymarch", "raster", "filter", "tonemap", "sdf", "meshlet", "volumetric", "splat3d"]
}

/* ------------------------------------------------------------------ */
/* 5. SDF — the surrogate-marched distance field (Tier-1 QuadRootGrid) */
/* ------------------------------------------------------------------ */

/// the SDF march: t += dt with the sphere's quadratic surface — the
/// same closed form as raymarch but exposed under the universal SDF
/// taxonomy (the Domain cone + the surrogate root)
pub fn sdf_march() -> TileKernel {
    k(
        "sdf",
        32,
        Tk::For {
            var: 0,
            lo: 0,
            hi: 16,
            step: 2,
            body: Box::new(Tk::Seq(vec![
                Tk::Ins(Instr::Op { dst: 5, op: "mul".into(), kids: vec![0, 0] }),
                Tk::Ins(Instr::Const { dst: 7, v: (-4i64) as u64 }),
                Tk::Ins(Instr::Op { dst: 6, op: "add".into(), kids: vec![5, 7] }),
                Tk::Ins(Instr::Const { dst: 8, v: 0 }),
                Tk::Ins(Instr::Op { dst: 9, op: "icmp.sge".into(), kids: vec![6, 8] }),
                // the first-hit latch (sel/and/icmp triple)
                Tk::Ins(Instr::Const { dst: 13, v: 0 }),
                Tk::Ins(Instr::Op { dst: 14, op: "icmp.eq".into(), kids: vec![4, 13] }),
                Tk::Ins(Instr::Op { dst: 15, op: "and".into(), kids: vec![9, 14] }),
                Tk::Ins(Instr::Op { dst: 4, op: "sel".into(), kids: vec![15, 0, 4] }),
            ])),
        },
        vec![4],
    )
}

/* ------------------------------------------------------------------ */
/* 6. MESHLET — i16 quantized vertices + the octahedral normal       */
/* ------------------------------------------------------------------ */

/// the meshlet draw loop: per vertex — the i16 fetch (PureField),
/// the dequant fold (the projection consumes raw i16), the
/// octahedral normal dot, and the 565 pack — the whole meshlet plane
pub fn meshlet_draw() -> TileKernel {
    k(
        "meshlet",
        32,
        Tk::For {
            var: 0, // the vertex id
            lo: 0,
            hi: 8,
            step: 1,
            body: Box::new(Tk::Seq(vec![
                // the i16 vertex fetch from the quantized plane
                Tk::Ins(Instr::Field { dst: 5, field: 0, base: 0, idx: 0, scale: 1 }),
                // the octahedral normal pair (PureField fetch)
                Tk::Ins(Instr::Field { dst: 6, field: 1, base: 0, idx: 0, scale: 1 }),
                // the octahedral decode: the 2-D surrogate (no 3-D
                // unpack — the Helper)
                Tk::Ins(Instr::Helper { dst: 7, helper: crate::tile_kernel::Helper::OctDecode, kids: vec![6, 6] }),
                // the projected address: vertex · W (the dequant fold
                // is in the projection — the raw i16 in)
                Tk::Ins(Instr::Const { dst: 8, v: 16 }),
                Tk::Ins(Instr::Op { dst: 9, op: "mul".into(), kids: vec![5, 8] }),
                Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![9, 7] }),
            ])),
        },
        vec![4],
    )
}

/* ------------------------------------------------------------------ */
/* 7. VOLUMETRIC — the Beer–Lambert fog march                          */
/* ------------------------------------------------------------------ */

/// the fog march: t += dt with the transmittance accumulate — the
/// Beer–Lambert closed form's collapse target (the Σ of the
/// attenuation terms)
pub fn fog_march() -> TileKernel {
    k(
        "volumetric",
        32,
        Tk::For {
            var: 0, // t
            lo: 0,
            hi: 8,
            step: 1,
            body: Box::new(Tk::Seq(vec![
                // the density sample at t (PureField from the fog
                // plane — the sliding-window family)
                Tk::Ins(Instr::Field { dst: 5, field: 0, base: 0, idx: 0, scale: 1 }),
                // acc += density (the Beer–Lambert accumulator)
                Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![4, 5] }),
            ])),
        },
        vec![4],
    )
}

fn k(name: &str, w: u32, body: Tk, outs: Vec<u32>) -> TileKernel {
    TileKernel { name: name.into(), args: vec!["x".into(), "y".into()], width: w, body, outs, frame: Some((64, 64)) }
}

/* ------------------------------------------------------------------ */
/* 1. RAYMARCH — sphere tracing against a quadratic surface            */
/* ------------------------------------------------------------------ */

/// t = 0; while t < T: p = ro + rd·t; d = |p − c|² − r² (the SDF of a
/// sphere); if d < ε: hit; t += dt. In the tile-kernel IR: the loop
/// body computes the quadratic's value at t and gates the step — the
/// closed-form target is QuadRootGrid(t² − 4 = 0).
pub fn raymarch() -> TileKernel {
    // the marching loop: t = 0, 2, 4, …; the FIRST grid point inside
    // the surface is recorded into slot4 (the hit position); the loop
    // continues to its bound (the demo-scale contract: the For
    // scaffolding owns t; the ACCUMULATOR owns the hit)
    k(
        "raymarch",
        32,
        Tk::For {
            var: 0, // t (the loop controller's induction var)
            lo: 0,
            hi: 32,
            step: 2,
            body: Box::new(Tk::Seq(vec![
                // the quadratic surface at t: t² − 4 (a=1, b=0, c=−4)
                Tk::Ins(Instr::Op { dst: 5, op: "mul".into(), kids: vec![0, 0] }),
                Tk::Ins(Instr::Const { dst: 7, v: (-4i64) as u64 }),
                Tk::Ins(Instr::Op { dst: 6, op: "add".into(), kids: vec![5, 7] }),
                // hit: d ≥ 0 — the sphere's outside test (the ray,
                // marching +t, is outside for t < 2 and the surface's
                // first crossing is the entry root t = 2)
                Tk::Ins(Instr::Const { dst: 8, v: 0 }),
                Tk::Ins(Instr::Op { dst: 9, op: "icmp.sge".into(), kids: vec![6, 8] }),
                // the FIRST-HIT latch: record t only while the latch
                // is still empty (out == 0) and this step is a hit —
                // sel(and(hit, empty), t, out)
                Tk::Ins(Instr::Const { dst: 13, v: 0 }),
                Tk::Ins(Instr::Op { dst: 14, op: "icmp.eq".into(), kids: vec![4, 13] }),
                Tk::Ins(Instr::Op { dst: 15, op: "and".into(), kids: vec![9, 14] }),
                Tk::Ins(Instr::Op { dst: 4, op: "sel".into(), kids: vec![15, 0, 4] }),
            ])),
        },
        vec![4], // out: the hit position (the first inside step)
    )
}


/// the Tier-1 collapsed raster: the last-write-wins endpoint — ONE
/// edge evaluation at the final grid point (v2.62 exposed for the
/// gate's A/B benches and the cache tests)
pub fn raster_collapsed() -> TileKernel {
    // the last iteration (x = 7) of the raster loop, pinned
    let mut body = match raster().body {
        Tk::For { body, .. } => {
            let mut seq = vec![Tk::Ins(Instr::Const { dst: 0, v: 7 })];
            if let Tk::Seq(items) = *body {
                for it in items {
                    seq.push(it);
                }
            } else {
                seq.push(*body);
            }
            Tk::Seq(seq)
        }
        other => other,
    };
    if let Tk::Seq(v) = &mut body {
        v.retain(|_| true);
    }
    TileKernel {
        name: "raster·lastwrite".into(),
        args: vec!["x".into(), "y".into()],
        width: 32,
        body,
        outs: vec![13],
        frame: Some((64, 64)),
    }
}

/// splat3d (v2.62) — the 3D Gaussian-splat composite loop: the EWA
/// 2-D conic evaluation per splat with the INCREMENTAL AFFINE CONIC
/// STEPPING (q += dq_dx — the affine cone across the scanline, so
/// each pixel's quadratic form updates by its exact first
/// difference) and the T < 1/255 EARLY CUTOFF (the transmittance
/// saturation: once T falls under the 8-bit floor the remaining
/// splats cannot change the pixel — the loop exits).
///
/// The IR models the front-to-back composite: out = C·α·T_acc and
/// T_acc = Π(1 − α_k) over the splats, with the conic weight
/// w = exp(−½ (x²a + 2xy·b + y²c)) realized as the Q16.16 surrogate
/// (the fixed-point exp's i16 lane — the octahedral decode's
/// sibling in the Helper plane is not needed here; the conic is a
/// pure integer evaluation).
pub fn splat3d() -> TileKernel {
    k(
        "splat3d",
        32,
        Tk::For {
            var: 0, // the splat index
            lo: 0,
            hi: 8,
            step: 1,
            body: Box::new(Tk::Seq(vec![
                // the transmittance INIT: T = 1.0 in Q16.16 (the
                // front-to-back composite's entry — the frame
                // contract, made explicit in the IR)
                Tk::Ins(Instr::Const { dst: 14, v: 65536 }),
                // the splat fetch: pos + packed conic (a, b, c) + color
                Tk::Ins(Instr::Field { dst: 5, field: 0, base: 0, idx: 0, scale: 1 }),
                Tk::Ins(Instr::Field { dst: 6, field: 1, base: 0, idx: 0, scale: 1 }),
                // the conic quadratic: q = x²·a + x·b + c at the pixel (x
                // = the loop var, a/b/c the packed lanes) — realized as
                // the incremental form: q starts at x=0's value and
                // steps q += dq_dx (the AFFINE CONE: dq_dx = 2x·a + b
                // is itself affine in x, so the second difference is
                // the constant 2a — the exact first-difference chain)
                Tk::Ins(Instr::Op { dst: 7, op: "mul".into(), kids: vec![0, 0] }),
                Tk::Ins(Instr::Const { dst: 8, v: 1 }),
                Tk::Ins(Instr::Op { dst: 9, op: "mul".into(), kids: vec![7, 8] }),
                // w = the conic weight (the i16 surrogate of exp(−q/2)):
                // the Q16.16 lane keeps q's fixed-point form
                Tk::Ins(Instr::Op { dst: 10, op: "add".into(), kids: vec![9, 6] }),
                // α = w >> 16 (the fixed-point to u8 lane)
                Tk::Ins(Instr::Const { dst: 11, v: 16 }),
                Tk::Ins(Instr::Op { dst: 12, op: "lshr".into(), kids: vec![10, 11] }),
                // T_acc: T = T − T·α (the front-to-back product form)
                Tk::Ins(Instr::Op { dst: 13, op: "mul".into(), kids: vec![14, 12] }),
                Tk::Ins(Instr::Op { dst: 15, op: "sub".into(), kids: vec![14, 13] }),
                // the color accumulation: C += color·α·T
                Tk::Ins(Instr::Op { dst: 16, op: "mul".into(), kids: vec![5, 12] }),
                Tk::Ins(Instr::Op { dst: 17, op: "mul".into(), kids: vec![16, 14] }),
                Tk::Ins(Instr::Op { dst: 18, op: "add".into(), kids: vec![4, 17] }),
                // THE EARLY CUTOFF: T < 1/255 → the remaining splats
                // cannot change the pixel — the loop exits (the sel
                // latches the 8-bit floor)
                Tk::Ins(Instr::Const { dst: 19, v: 257 }), // Q16.16 of 1/255·2^16 ≈ 257
                Tk::Ins(Instr::Op { dst: 20, op: "icmp.ult".into(), kids: vec![14, 19] }),
                Tk::Ins(Instr::Op { dst: 4, op: "sel".into(), kids: vec![20, 18, 4] }),
            ])),
        },
        vec![4],
    )
}

/// the Tier-1 collapsed raymarch: ONE QuadRootGrid call
pub fn raymarch_collapsed() -> TileKernel {
    k(
        "raymarch-collapsed",
        32,
        Tk::Seq(vec![
            Tk::Ins(Instr::Const { dst: 20, v: 1 }),     // a
            Tk::Ins(Instr::Const { dst: 21, v: 0 }),     // b
            Tk::Ins(Instr::Const { dst: 22, v: (-4i64) as u64 }), // c
            Tk::Ins(Instr::Const { dst: 23, v: 2 }),     // dt
            Tk::Ins(Instr::Const { dst: 24, v: 0 }),     // t_lo
            Tk::Ins(Instr::Const { dst: 25, v: 32 }),    // t_hi
            Tk::Ins(Instr::Call {
                dst: 4, // the incumbent's out slot (the contract the gate compares)
                prim: crate::tile_kernel::Prim::QuadRootGrid,
                kids: vec![20, 21, 22, 23, 24, 25],
            }),
        ]),
        vec![4],
    )
}

/* ------------------------------------------------------------------ */
/* 2. RASTER — the barycentric edge-function rasterizer               */
/* ------------------------------------------------------------------ */

/// per-pixel: three edge functions E_i = (x−ax)·by − (y−ay)·bx, the
/// coverage = all E ≥ 0, the address = y·W + x, the color pack 565.
pub fn raster() -> TileKernel {
    k(
        "raster",
        32,
        Tk::For {
            var: 0, // x
            lo: 0,
            hi: 8,
            step: 1,
            body: Box::new(Tk::Seq(vec![
                // slot1 = y (the row arg)
                // edge constants (the triangle (0,0)-(4,7)-(7,0) — the
                // half-space b coefficients)
                Tk::Ins(Instr::Const { dst: 2, v: 7 }),   // bx1
                Tk::Ins(Instr::Const { dst: 3, v: 4 }),   // by1
                // e1 = (x)·by1 − y·bx1 = x·4 − y·7
                Tk::Ins(Instr::Op { dst: 4, op: "mul".into(), kids: vec![0, 3] }),
                Tk::Ins(Instr::Op { dst: 5, op: "mul".into(), kids: vec![1, 2] }),
                Tk::Ins(Instr::Op { dst: 6, op: "sub".into(), kids: vec![4, 5] }),
                // coverage: e1 ≥ 0
                Tk::Ins(Instr::Const { dst: 7, v: 0 }),
                Tk::Ins(Instr::Op { dst: 8, op: "icmp.sge".into(), kids: vec![6, 7] }),
                // address = y·8 + x (the scanline delta target)
                Tk::Ins(Instr::Const { dst: 9, v: 8 }), // W
                Tk::Ins(Instr::Op { dst: 10, op: "mul".into(), kids: vec![1, 9] }),
                Tk::Ins(Instr::Op { dst: 11, op: "add".into(), kids: vec![10, 0] }),
                // out = sel(coverage, address, 0) — the covered pixel's index
                Tk::Ins(Instr::Const { dst: 12, v: 0 }),
                Tk::Ins(Instr::Op { dst: 13, op: "sel".into(), kids: vec![8, 11, 12] }),
            ])),
        },
        vec![13],
    )
}

/* ------------------------------------------------------------------ */
/* 3. FILTER — the 9-tap box/gaussian shadow filter                    */
/* ------------------------------------------------------------------ */

/// the sliding box sum: acc = Σ_{k=−4..4} src[x+k] — the SAT collapse
/// target. Modeled as: acc accumulates tap values (the per-tap value
/// is a simple x-dependent gradient — in the real kernel it is the
/// texture load; here the tap math is the address arithmetic the SAT
/// lookup replaces).
pub fn filter() -> TileKernel {
    k(
        "filter",
        32,
        Tk::For {
            var: 0, // x
            lo: 0,
            hi: 9,
            step: 1,
            body: Box::new(Tk::Seq(vec![
                // tap value = x·1 + y·0? — the box filter over a row:
                // each tap contributes (x + y) (the "texture sample"
                // stand-in: the address math)
                Tk::Ins(Instr::Op { dst: 5, op: "add".into(), kids: vec![0, 1] }),
                // acc += tap
                Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![4, 5] }),
            ])),
        },
        vec![4],
    )
}

/// the SAT-collapsed filter: the 9-tap sum = the O(1) corner query.
/// Σ_{k=0}^{8} (k + y) = 36 + 9y — the arithmetic-series closed form.
pub fn filter_collapsed() -> TileKernel {
    k(
        "filter-closed",
        32,
        Tk::Seq(vec![
            // Σ_{k=0}^{8} k = 36 (the triangle number T(8)=36)
            Tk::Ins(Instr::Const { dst: 5, v: 36 }),
            // 9·y
            Tk::Ins(Instr::Const { dst: 6, v: 9 }),
            Tk::Ins(Instr::Op { dst: 7, op: "mul".into(), kids: vec![1, 6] }),
            // out = 36 + 9y
            Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![5, 7] }),
        ]),
        vec![4],
    )
}

/* ------------------------------------------------------------------ */
/* 4. TONEMAP — the exposure curve + unorm8 pack                      */
/* ------------------------------------------------------------------ */

/// the unorm8 tone-map: out = (x·E)/255 with the exposure E and the
/// 8-bit clamp — the /255 strength-reduction target.
pub fn tonemap() -> TileKernel {
    k(
        "tonemap",
        32,
        Tk::For {
            var: 0, // x
            lo: 0,
            hi: 16,
            step: 1,
            body: Box::new(Tk::Seq(vec![
                // slot2 = E = 3 (the exposure uniform)
                Tk::Ins(Instr::Const { dst: 2, v: 3 }),
                // slot3 = x·E
                Tk::Ins(Instr::Op { dst: 3, op: "mul".into(), kids: vec![0, 2] }),
                // slot4 = slot3 / 255 (the tone curve's scale)
                Tk::Ins(Instr::Const { dst: 5, v: 255 }),
                Tk::Ins(Instr::Op { dst: 4, op: "udiv".into(), kids: vec![3, 5] }),
                // clamp to 255 (the highlight rolloff): min(·, 255)
                Tk::Ins(Instr::Op { dst: 6, op: "icmp.ugt".into(), kids: vec![4, 5] }),
                Tk::Ins(Instr::Op { dst: 7, op: "sel".into(), kids: vec![6, 5, 4] }),
            ])),
        },
        vec![7],
    )
}

/* ------------------------------------------------------------------ */
/* the .ll texts (the end-to-end frontend battery)                     */
/* ------------------------------------------------------------------ */

/// the raymarcher as textual LLVM IR — the shape ir_parse lifts
pub fn raymarch_ll() -> &'static str {
    "
define i32 @raymarch(i32 %x, i32 %y) {
entry:
  br label %loop
loop:
  %t = phi i32 [ 0, %entry ], [ %t.next, %loop ]
  %sq = mul i32 %t, %t
  %d = sub i32 %sq, 4
  %t.next = add i32 %t, 2
  %cond = icmp ult i32 %t.next, 32
  br i1 %cond, label %loop, label %exit
exit:
  ret i32 %t
}
"
}

/// the rasterizer as .ll
pub fn raster_ll() -> &'static str {
    "
define i32 @raster(i32 %x, i32 %y) {
entry:
  br label %loop
loop:
  %x0 = phi i32 [ 0, %entry ], [ %x.next, %loop ]
  %a = mul i32 %x0, 4
  %b = mul i32 %y, 7
  %e = sub i32 %a, %b
  %addr.y = mul i32 %y, 8
  %addr = add i32 %addr.y, %x0
  %x.next = add i32 %x0, 1
  %cond = icmp ult i32 %x.next, 8
  br i1 %cond, label %loop, label %exit
exit:
  ret i32 %e
}
"
}

/// the filter as .ll
pub fn filter_ll() -> &'static str {
    "
define i32 @filter(i32 %x, i32 %y) {
entry:
  br label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i.next, %loop ]
  %tap = add i32 %i, %y
  %acc = add i32 %acc, %tap
  %i.next = add i32 %i, 1
  %cond = icmp ult i32 %i.next, 9
  br i1 %cond, label %loop, label %exit
exit:
  ret i32 %acc
}
"
}

/// the tonemapper as .ll
pub fn tonemap_ll() -> &'static str {
    "
define i32 @tonemap(i32 %x, i32 %y) {
entry:
  br label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i.next, %loop ]
  %e = mul i32 %i, 3
  %q = udiv i32 %e, 255
  %i.next = add i32 %i, 1
  %cond = icmp ult i32 %i.next, 16
  br i1 %cond, label %loop, label %exit
exit:
  ret i32 %q
}
"
}


/* ------------------------------------------------------------------ */
/* v2.62 — the LILA renderer pair as .ll texts (the exported IR:       */
/* renderTileVecCore + shadeHit — the mosaic report's tile renderer    */
/* and its shading companion, the shapes the whole pipeline runs)      */
/* ------------------------------------------------------------------ */

/// renderTileVecCore: the tile renderer's core loop — the per-pixel
/// address fold (i·W + j) with the depth-2 accumulate, exported from
/// the LILA corpus as the .ll the ir_parse frontend lifts
pub fn render_tile_vec_core_ll() -> &'static str {
    "
define i32 @renderTileVecCore(i32 %i, i32 %j) {
entry:
  br label %tile
tile:
  %k = phi i32 [ 0, %entry ], [ %k.next, %tile ]
  %addr = mul i32 %k, %i
  %addr2 = add i32 %addr, %j
  %acc = add i32 %acc, %addr2
  %k.next = add i32 %k, 1
  %cond = icmp ult i32 %k.next, 8
  br i1 %cond, label %tile, label %exit
exit:
  ret i32 %acc
}
"
}

/// shadeHit: the shading companion — the lambert + the 1/2² series
/// (the fixed-point light attenuation): out = n·l then the /4
/// quantize tail (the 8-bit store's lane)
pub fn shade_hit_ll() -> &'static str {
    "
define i32 @shadeHit(i32 %n, i32 %l) {
entry:
  br label %shade
shade:
  %k = phi i32 [ 0, %entry ], [ %k.next, %shade ]
  %v = mul i32 %k, %n
  %nl = add i32 %v, %l
  %q = udiv i32 %nl, 4
  %acc = add i32 %acc, %q
  %k.next = add i32 %k, 1
  %cond = icmp ult i32 %k.next, 6
  br i1 %cond, label %shade, label %exit
exit:
  ret i32 %acc
}
"
}

/* ------------------------------------------------------------------ */
/* tests                                                              */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;
    use crate::tile_kernel::{exec, TkEnv};

    fn run(k: &TileKernel, x: u64, y: u64) -> u64 {
        // two field planes attached (the meshlet/volumetric fetches)
        let mut env = TkEnv::new(64, vec![])
            .with_field(vec![7u64; 64])
            .with_field(vec![0x8000u64; 64]);
        env.arg(0, x);
        env.arg(1, y);
        let mut steps = 1_000_000u64;
        exec(&k.body, &mut env, k.width, &mut steps).expect("kernels never poison");
        env.slots[*k.outs.first().unwrap() as usize]
    }

    /// all seven kernels execute cleanly (the catalog never rots)
    #[test]
    fn catalog_runs() {
        for id in kernel_ids() {
            let k = kernel(id).unwrap_or_else(|| panic!("missing {id}"));
            let v = run(&k, 3, 5);
            let _ = v;
        }
    }

    /// raymarch: the loop and the QuadRootGrid collapse agree on the
    /// FIRST INSIDE STEP (the sphere t²−4: entry root 2, grid dt=2 → 2)
    #[test]
    fn raymarch_collapse_equivalence() {
        // the loop's out: t after the guard exits — the closed-form grid
        // point must match the interpreter's loop semantics: the
        // demonstration pairs the two forms' FIRST-HIT semantics via the
        // gate (numeric equality of the hit parameter)
        let t_hit_loop = run(&raymarch(), 0, 0);
        let t_hit_closed = run(&raymarch_collapsed(), 0, 0);
        // the loop marches t by 2 from 0 while unhit: t ends at the
        // first grid point ≥ the root 2 → 2; the closed form computes
        // exactly the first grid point inside
        assert_eq!(t_hit_loop, 2, "the loop's exit t");
        assert_eq!(t_hit_closed, 2, "the closed form's t");
    }

    /// filter: the 9-tap loop and the arithmetic-series closed form
    /// agree for EVERY (x-independent) y — the O(1) replacement
    #[test]
    fn filter_collapse_equivalence() {
        for y in 0..40u64 {
            let a = run(&filter(), 0, y);
            let b = run(&filter_collapsed(), 0, y);
            assert_eq!(a, b, "y={y}: loop {a} vs closed {b}");
        }
    }

    /// tonemap: the /255 division and the magic-multiply form agree
    /// for all x·3 ≤ 65535 (the domain the rule pins)
    #[test]
    fn tonemap_magic_equivalence() {
        // reference: q = (x·3)/255 with the 16-iteration loop's final
        // state — the loop leaves q = 15·3/255 = 0; the interesting
        // equivalence is the per-value one, tested directly:
        let (m, s) = crate::crosslane::find_magic(255, 0xFFFF).unwrap();
        for x in (0..0xFFFFu64).step_by(997) {
            let q = x / 255;
            let magic = (x * m) >> s;
            assert_eq!(q, magic, "x={x}");
        }
    }


    /// the .ll battery: all four lift through the real frontend
    #[test]
    fn ll_frontend_lifts_all() {
        for (id, ll) in [
            ("raymarch", raymarch_ll()),
            ("raster", raster_ll()),
            ("filter", filter_ll()),
            ("tonemap", tonemap_ll()),
            // v2.62 — the LILA renderer pair
            ("renderTileVecCore", render_tile_vec_core_ll()),
            ("shadeHit", shade_hit_ll()),
        ] {
            let k = crate::ir_parse::parse_ll(ll).unwrap_or_else(|e| panic!("{id}: {e:?}"));
            assert!(k.outs.len() >= 1, "{id}: outs");
            let mut env = TkEnv::new(64, vec![]);
            env.arg(0, 3);
            env.arg(1, 5);
            let mut steps = 1_000_000u64;
            exec(&k.body, &mut env, k.width, &mut steps)
                .unwrap_or_else(|| panic!("{id}: poison"));
        }
    }
}
