//! OmniMath·corpus — the MOSAIC kernel corpus (the Rust port of
//! `corpus.py`).
//!
//! The kernels are RECONSTRUCTED from the LILA v73 MOSAIC report (Table 3
//! per-kind quadratics, the solveQuad Kahan pairing, the pixel-loop
//! ledger in Section 9, and the Prep data model in Section 5).  Sources
//! are byte-identical to the Python originals (the f-string holes for
//! MISS / S_NEAR / S_FAR are inlined with the same values).
//!
//! Op contract (the report's determinism section): + - x / sqrt abs min
//! max select under strict IEEE; copysign appears in the documented Kahan
//! pairing.  MISS = -1e30 (the batcher's miss-marker convention), S_NEAR
//! = 0.5, S_FAR = 50.0 (the report's section-9 pinhole constants), ray
//! d = (u, v, 1).

use super::eval::Env;
use super::f32 as F;
use super::passes::optimize;
use super::interval::Iv;
use std::collections::HashMap;

pub const MISS: &str = "-1.0e30";
pub const S_NEAR: &str = "0.5";
pub const S_FAR: &str = "50.0";

const ROT: &str = "\
let dlx = r00*dx + r01*dy + r02*dz;
let dly = r10*dx + r11*dy + r12*dz;
let dlz = r20*dx + r21*dy + r22*dz;
";

const QUAD_TAIL: &str = "\
let h = hh*0.5;
let disc = h*h - A*C;
let q = 0.0 - (h + copysign(sqrt(disc), h));
let t0 = q/A;
let t1 = C/q;
let qin = t0 < t1 ? t0 : t1;
let qout = t0 < t1 ? t1 : t0;
";

// ---------------------------------------------------------------------------
// the per-visit overhead kernels (world frame)

pub const K_REJECT: &str = "\
let dd = ocx*dx + ocy*dy + ocz*dz;
let len2 = dx*dx + dy*dy + dz*dz;
ret oc2 - dd*dd/len2 - rb2
"; // > 0 means miss (signed margin vs the pack-computed rb2)

pub const K_SKIP: &str = "\
let len2 = dx*dx + dy*dy + dz*dz;
let len = sqrt(len2);
ret t_base/len - (best*1.001 + 0.0001)
";

pub const K_GLOW: &str = "\
let dd = ocx*dx + ocy*dy + ocz*dz;
let len2 = dx*dx + dy*dy + dz*dz;
let tc = 0.0 - dd/len2;
let ts = tc < 0.5 ? 0.5 : (tc > 50.0 ? 50.0 : tc);
let qx = ocx + ts*dx;
let qy = ocy + ts*dy;
let qz = ocz + ts*dz;
let d2 = qx*qx + qy*qy + qz*qz;
let k = 1.0 - d2/R2;
let a = k < 0.0 ? 0.0 : k;
ret a*a
";

// ---------------------------------------------------------------------------
// the solids (Table 3) — sources assembled below (ELLIPSOID_SRC etc.)

pub const K_QUADFORM: &str = "\
let disc = b*b - 4.0*a*c;
let sq = sqrt(disc);
let r0 = (0.0 - b + sq)/(2.0*a);
let r1 = (0.0 - b - sq)/(2.0*a);
ret r0 < r1 ? r0 : r1
";

pub const K_SMOOTHSTEP: &str = "\
let d = e1 - e0;
let t = (x - e0)/d;
let tc = t < 0.0 ? 0.0 : (t > 1.0 ? 1.0 : t);
ret tc*tc*(3.0 - 2.0*tc)
";

// ---------------------------------------------------------------------------
// kernel specs: domains, stage map, derived prep values, provenance notes.
// Domains are the DECLARED input contracts (the report's pinhole geometry:
// ray d = (u, v, 1), dz exactly 1; positive kind scales; the hero-scene
// world box).  The verifier samples within these domains plus their
// boundary shell; guarded rewrites are sound on exactly this contract.

pub const PIXEL_VARS: &[(&str, f64, f64)] =
    &[("dx", -1.8, 1.8), ("dy", -1.8, 1.8), ("dz", 1.0, 1.0)];

pub type StageMap = HashMap<String, u8>;

/// the rotation/prep stage constants: everything prim-plane → 0, the ray
/// → 1
pub fn rot_stage() -> StageMap {
    let mut m = StageMap::new();
    for v in [
        "r00", "r01", "r02", "r10", "r11", "r12", "k0", "k1", "k2", "k3",
        "z0", "z1", "r1", "R2", "ocx", "ocy", "ocz", "oc2", "rb2", "t_base",
        "lx", "ly", "lz", "a", "b", "c", "e0", "e1", "BIG", "NBIG",
    ] {
        m.insert(v.to_string(), 0);
    }
    for v in ["dx", "dy", "dz", "best"] {
        m.insert(v.to_string(), 1);
    }
    m
}

/// the verifier's stage map: rot_stage + this kernel's own var split
pub fn stage_map(
    frame_vars: &[(&str, f64, f64)],
    pixel_vars: &[(&str, f64, f64)],
) -> StageMap {
    let mut st = rot_stage();
    for (name, _, _) in frame_vars {
        st.insert(name.to_string(), 0);
    }
    for (name, _, _) in pixel_vars {
        st.insert(name.to_string(), 1);
    }
    st
}

/// Physically-consistent derived Prep values (oc2, t_base, rb2).
pub fn derive_frame(env: &mut Env) {
    let ocx = env["ocx"];
    let ocy = env["ocy"];
    let ocz = env["ocz"];
    env.insert(
        "oc2".into(),
        F::f32_round(F::f32_round(F::f32_round(ocx * ocx) + F::f32_round(ocy * ocy))
            + F::f32_round(ocz * ocz)),
    );
    let rb = env["_rb"];
    env.insert("rb2".into(), F::f32_round(rb * rb));
    let occ = F::sqrt(env["oc2"]);
    env.insert("t_base".into(), F::f32_round(occ - rb));
}

pub fn no_derive(_env: &mut Env) {}

pub struct KernelSpec {
    pub name: &'static str,
    pub source: &'static str,
    /// frame_vars: (name, lo, hi) — sampled per frame+prim
    pub frame_vars: &'static [(&'static str, f64, f64)],
    pub derived: fn(&mut Env),
    pub pixel_vars: &'static [(&'static str, f64, f64)],
    pub note: &'static str,
}

pub const FRAME_COMMON: &[(&str, f64, f64)] = &[
    ("k0", 0.05, 20.0),
    ("k1", 0.05, 20.0),
    ("k2", 0.05, 20.0),
    ("k3", -20.0, 20.0),
    ("z0", -40.0, 5.0),
    ("z1", -5.0, 40.0),
    ("r1", 0.1, 20.0),
    ("R2", 0.01, 2500.0),
    ("ocx", -60.0, 60.0),
    ("ocy", -60.0, 60.0),
    ("ocz", 2.0, 60.0),
    ("lx", -60.0, 60.0),
    ("ly", -60.0, 60.0),
    ("lz", -60.0, 60.0),
    ("_rb", 0.05, 30.0), // underscore: seed for the derived rb2
];

pub const ROT_ROWS: &[(&str, f64, f64)] = &[
    ("r00", -1.0, 1.0),
    ("r01", -1.0, 1.0),
    ("r02", -1.0, 1.0),
    ("r10", -1.0, 1.0),
    ("r11", -1.0, 1.0),
    ("r12", -1.0, 1.0),
    ("r20", -1.0, 1.0),
    ("r21", -1.0, 1.0),
    ("r22", -1.0, 1.0),
];

/// the solid kernels' frame vars: FRAME_COMMON + ROT_ROWS (Python
/// `_FRAME_COMMON + _ROT_ROWS`)
pub const FRAME_ROT: &[(&str, f64, f64)] = &[
    ("k0", 0.05, 20.0),
    ("k1", 0.05, 20.0),
    ("k2", 0.05, 20.0),
    ("k3", -20.0, 20.0),
    ("z0", -40.0, 5.0),
    ("z1", -5.0, 40.0),
    ("r1", 0.1, 20.0),
    ("R2", 0.01, 2500.0),
    ("ocx", -60.0, 60.0),
    ("ocy", -60.0, 60.0),
    ("ocz", 2.0, 60.0),
    ("lx", -60.0, 60.0),
    ("ly", -60.0, 60.0),
    ("lz", -60.0, 60.0),
    ("_rb", 0.05, 30.0),
    ("r00", -1.0, 1.0),
    ("r01", -1.0, 1.0),
    ("r02", -1.0, 1.0),
    ("r10", -1.0, 1.0),
    ("r11", -1.0, 1.0),
    ("r12", -1.0, 1.0),
    ("r20", -1.0, 1.0),
    ("r21", -1.0, 1.0),
    ("r22", -1.0, 1.0),
];

const CAPSULE_SRC: &str = "\
let dlx = r00*dx + r01*dy + r02*dz;
let dly = r10*dx + r11*dy + r12*dz;
let dlz = r20*dx + r21*dy + r22*dz;

let BIG = 1.0e30;
let NBIG = 0.0 - 1.0e30;
let dz0 = lz - z0;
let dz1 = lz - z1;
let A0 = dlx*dlx + dly*dly + dlz*dlz;
let hh0 = lx*dlx + ly*dly + dz0*dlz;
let C0 = lx*lx + ly*ly + dz0*dz0 - r1*r1;
let A1 = dlx*dlx + dly*dly + dlz*dlz;
let hh1 = lx*dlx + ly*dly + dz1*dlz;
let C1 = lx*lx + ly*ly + dz1*dz1 - r1*r1;
let Ac = k0*(dlx*dlx + dly*dly);
let hhc = k0*lx*dlx + k0*ly*dly;
let Cc = k0*(lx*lx + ly*ly) - 1.0;
let h0 = hh0*0.5;
let disc0 = h0*h0 - A0*C0;
let q0 = 0.0 - (h0 + copysign(sqrt(disc0), h0));
let p00 = q0/A0;
let p01 = C0/q0;
let in0 = disc0 < 0.0 ? BIG : (p00 < p01 ? p00 : p01);
let out0 = disc0 < 0.0 ? NBIG : (p00 < p01 ? p01 : p00);
let h1 = hh1*0.5;
let disc1 = h1*h1 - A1*C1;
let q1 = 0.0 - (h1 + copysign(sqrt(disc1), h1));
let p10 = q1/A1;
let p11 = C1/q1;
let in1 = disc1 < 0.0 ? BIG : (p10 < p11 ? p10 : p11);
let out1 = disc1 < 0.0 ? NBIG : (p10 < p11 ? p11 : p10);
let hc = hhc*0.5;
let discc = hc*hc - Ac*Cc;
let qc = 0.0 - (hc + copysign(sqrt(discc), hc));
let pc0 = qc/Ac;
let pc1 = Cc/qc;
let qinc = pc0 < pc1 ? pc0 : pc1;
let qoutc = pc0 < pc1 ? pc1 : pc0;
let sz0 = z0 - lz;
let sz1 = z1 - lz;
let sa = sz0/dlz;
let sb = sz1/dlz;
let smin = sa < sb ? sa : sb;
let smax = sa < sb ? sb : sa;
let inc = qinc > smin ? qinc : smin;
let outc = qoutc < smax ? qoutc : smax;
let m01 = in0 < in1 ? in0 : in1;
let tin = m01 < inc ? m01 : inc;
let w01 = out0 > out1 ? out0 : out1;
let tout = w01 > outc ? w01 : outc;
ret (tin > tout || tout < 0.0) ? -1.0e30 : tin
"; // the v72 convex-union law: entry = min over piece entries, exit = max
   // over piece exits; missed pieces degrade to ±BIG so the union
   // arithmetic absorbs them (BIG = 1e30, the f32 marker scale)

/// the 13-kernel MOSAIC corpus
pub fn kernels() -> Vec<KernelSpec> {
    vec![
        KernelSpec {
            name: "reject",
            source: K_REJECT,
            frame_vars: &[
                ("ocx", -60.0, 60.0),
                ("ocy", -60.0, 60.0),
                ("ocz", 2.0, 60.0),
                ("_rb", 0.05, 30.0),
            ],
            derived: derive_frame,
            pixel_vars: PIXEL_VARS,
            note: "pixel step 2: world-frame bounding-sphere reject (report ~8 flops)",
        },
        KernelSpec {
            name: "skip",
            source: K_SKIP,
            frame_vars: &[("t_base", -70.0, 60.0)],
            derived: no_derive,
            pixel_vars: &[
                ("dx", -1.8, 1.8),
                ("dy", -1.8, 1.8),
                ("dz", 1.0, 1.0),
                ("best", 0.0, 60.0),
            ],
            note: "pixel step 1: front-to-back skip test (report: t_base/|d| > best*1.001 + 1e-4)",
        },
        KernelSpec {
            name: "glow",
            source: K_GLOW,
            frame_vars: &[
                ("ocx", -60.0, 60.0),
                ("ocy", -60.0, 60.0),
                ("ocz", 2.0, 60.0),
                ("R2", 0.01, 2500.0),
            ],
            derived: no_derive,
            pixel_vars: PIXEL_VARS,
            note: "pixel step 3: additive glow kernel (report ~12 flops)",
        },
        KernelSpec {
            name: "ellipsoid",
            source: ELLIPSOID_SRC,
            frame_vars: FRAME_ROT,
            derived: derive_frame,
            pixel_vars: PIXEL_VARS,
            note: "Table 3 ellipsoid row + the Kahan stable quadratic",
        },
        KernelSpec {
            name: "cylinder",
            source: CYLINDER_SRC,
            frame_vars: FRAME_ROT,
            derived: derive_frame,
            pixel_vars: PIXEL_VARS,
            note: "Table 3 cylinder row (elliptical, capped)",
        },
        KernelSpec {
            name: "cone",
            source: CONE_SRC,
            frame_vars: FRAME_ROT,
            derived: derive_frame,
            pixel_vars: PIXEL_VARS,
            note: "Table 3 cone row (elliptical frustum, rz = k2*lz+k3)",
        },
        KernelSpec {
            name: "paraboloid",
            source: PARABOLOID_SRC,
            frame_vars: FRAME_ROT,
            derived: derive_frame,
            pixel_vars: PIXEL_VARS,
            note: "Table 3 paraboloid row (capped)",
        },
        KernelSpec {
            name: "hyperboloid",
            source: HYPERBOLOID_SRC,
            frame_vars: FRAME_ROT,
            derived: derive_frame,
            pixel_vars: PIXEL_VARS,
            note: "Table 3 hyperboloid-1 row (capped)",
        },
        KernelSpec {
            name: "box",
            source: BOX_SRC,
            frame_vars: FRAME_ROT,
            derived: derive_frame,
            pixel_vars: PIXEL_VARS,
            note: "Table 3 box row: the degenerate quadric, 3 slabs on the unit cube with reciprocal half extents",
        },
        KernelSpec {
            name: "disc",
            source: DISC_SRC,
            frame_vars: FRAME_ROT,
            derived: derive_frame,
            pixel_vars: PIXEL_VARS,
            note: "Table 3 disc row: plane solve + 2D conic inside test (report ~10 flops)",
        },
        KernelSpec {
            name: "capsule",
            source: CAPSULE_SRC,
            frame_vars: FRAME_ROT,
            derived: derive_frame,
            pixel_vars: PIXEL_VARS,
            note: "the v72 capsule: convex-union law over cylinder + two end spheres (report ~75 flops)",
        },
        KernelSpec {
            name: "quadform",
            source: K_QUADFORM,
            frame_vars: &[("a", 0.5, 4.0), ("b", -10.0, 10.0), ("c", -10.0, 10.0)],
            derived: no_derive,
            pixel_vars: &[],
            note: "'other stuff': the textbook quadratic formula",
        },
        KernelSpec {
            name: "smoothstep",
            source: K_SMOOTHSTEP,
            frame_vars: &[("e0", -5.0, 5.0), ("e1", -5.0, 10.0), ("x", -10.0, 10.0)],
            derived: no_derive,
            pixel_vars: &[],
            note: "'other stuff': clamp+smoothstep, the shader staple",
        },
    ]
}

pub fn kernel_by_name(name: &str) -> Option<KernelSpec> {
    kernels().into_iter().find(|k| k.name == name)
}

/// the declared domains of a kernel (frame + pixel + the derived-wide
/// trio), as exact Iv — the verifier's and optimizer's shared contract
pub fn domains_for(spec: &KernelSpec) -> HashMap<String, Iv> {
    let mut d = HashMap::new();
    for (name, lo, hi) in spec.frame_vars {
        d.insert(
            name.to_string(),
            Iv::new(
                super::interval::Bound::Fin(F::frac_of(F::f32_round(*lo))),
                super::interval::Bound::Fin(F::frac_of(F::f32_round(*hi))),
            false,
            ),
        );
    }
    for (name, lo, hi) in spec.pixel_vars {
        d.insert(
            name.to_string(),
            super::interval::Iv::new(
                super::interval::Bound::Fin(F::frac_of(F::f32_round(*lo))),
                super::interval::Bound::Fin(F::frac_of(F::f32_round(*hi))),
            false,
            ),
        );
    }
    // derived consts get wide honest domains (they are prep outputs)
    for (v, lo, hi) in [("oc2", 0.0, 11000.0), ("rb2", 0.0, 1000.0), ("t_base", -70.0, 60.0)] {
        d.entry(v.to_string()).or_insert(Iv::new(
            super::interval::Bound::Fin(super::big::Frac::from_i64(lo as i64)),
            super::interval::Bound::Fin(super::big::Frac::from_i64(hi as i64)),
        false,
        ));
    }
    d
}

/// convenience: optimize a kernel by name with its own domains/stages
pub fn optimize_kernel(spec: &KernelSpec) -> super::passes::Staged {
    let p = super::parser::parse_program(spec.source).expect("corpus kernels parse");
    let domains = domains_for(spec);
    let stages = stage_map(spec.frame_vars, spec.pixel_vars);
    optimize(&p, &domains, &stages)
}

// the assembled solid-kernel sources (ROT + Table-3 row + QUAD_TAIL + ret)
pub const ELLIPSOID_SRC: &str = "\
let dlx = r00*dx + r01*dy + r02*dz;
let dly = r10*dx + r11*dy + r12*dz;
let dlz = r20*dx + r21*dy + r22*dz;

let A = k0*dlx*dlx + k1*dly*dly + k2*dlz*dlz;
let hh = k0*lx*dlx + k1*ly*dly + k2*lz*dlz;
let C = k0*lx*lx + k1*ly*ly + k2*lz*lz - 1.0;
let h = hh*0.5;
let disc = h*h - A*C;
let q = 0.0 - (h + copysign(sqrt(disc), h));
let t0 = q/A;
let t1 = C/q;
let qin = t0 < t1 ? t0 : t1;
let qout = t0 < t1 ? t1 : t0;
ret disc < 0.0 ? -1.0e30 : qin
";

pub const CYLINDER_SRC: &str = "\
let dlx = r00*dx + r01*dy + r02*dz;
let dly = r10*dx + r11*dy + r12*dz;
let dlz = r20*dx + r21*dy + r22*dz;

let A = k0*dlx*dlx + k1*dly*dly;
let hh = k0*lx*dlx + k1*ly*dly;
let C = k0*lx*lx + k1*ly*ly - 1.0;
let h = hh*0.5;
let disc = h*h - A*C;
let q = 0.0 - (h + copysign(sqrt(disc), h));
let t0 = q/A;
let t1 = C/q;
let qin = t0 < t1 ? t0 : t1;
let qout = t0 < t1 ? t1 : t0;
let sz0 = z0 - lz;
let sz1 = z1 - lz;
let sa = sz0/dlz;
let sb = sz1/dlz;
let smin = sa < sb ? sa : sb;
let smax = sa < sb ? sb : sa;
let tin = qin > smin ? qin : smin;
let tout = qout < smax ? qout : smax;
ret (disc < 0.0 || tin > tout) ? -1.0e30 : tin
";

pub const CONE_SRC: &str = "\
let dlx = r00*dx + r01*dy + r02*dz;
let dly = r10*dx + r11*dy + r12*dz;
let dlz = r20*dx + r21*dy + r22*dz;

let rz = k2*lz + k3;
let A = k0*dlx*dlx + k1*dly*dly - (k2*dlz)*(k2*dlz);
let hh = k0*lx*dlx + k1*ly*dly - rz*dlz;
let C = k0*lx*lx + k1*ly*ly - rz*rz;
let h = hh*0.5;
let disc = h*h - A*C;
let q = 0.0 - (h + copysign(sqrt(disc), h));
let t0 = q/A;
let t1 = C/q;
let qin = t0 < t1 ? t0 : t1;
let qout = t0 < t1 ? t1 : t0;
let sz0 = z0 - lz;
let sz1 = z1 - lz;
let sa = sz0/dlz;
let sb = sz1/dlz;
let smin = sa < sb ? sa : sb;
let smax = sa < sb ? sb : sa;
let tin = qin > smin ? qin : smin;
let tout = qout < smax ? qout : smax;
ret (disc < 0.0 || tin > tout) ? -1.0e30 : tin
";

pub const PARABOLOID_SRC: &str = "\
let dlx = r00*dx + r01*dy + r02*dz;
let dly = r10*dx + r11*dy + r12*dz;
let dlz = r20*dx + r21*dy + r22*dz;

let A = k0*dlx*dlx + k1*dly*dly;
let hh = k0*lx*dlx + k1*ly*dly - dlz*0.5;
let C = k0*lx*lx + k1*ly*ly - lz;
let h = hh*0.5;
let disc = h*h - A*C;
let q = 0.0 - (h + copysign(sqrt(disc), h));
let t0 = q/A;
let t1 = C/q;
let qin = t0 < t1 ? t0 : t1;
let qout = t0 < t1 ? t1 : t0;
let sz0 = z0 - lz;
let sz1 = z1 - lz;
let sa = sz0/dlz;
let sb = sz1/dlz;
let smin = sa < sb ? sa : sb;
let smax = sa < sb ? sb : sa;
let tin = qin > smin ? qin : smin;
let tout = qout < smax ? qout : smax;
ret (disc < 0.0 || tin > tout) ? -1.0e30 : tin
";

pub const HYPERBOLOID_SRC: &str = "\
let dlx = r00*dx + r01*dy + r02*dz;
let dly = r10*dx + r11*dy + r12*dz;
let dlz = r20*dx + r21*dy + r22*dz;

let A = k0*dlx*dlx + k1*dly*dly - k2*dlz*dlz;
let hh = k0*lx*dlx + k1*ly*dly - k2*lz*dlz;
let C = k0*lx*lx + k1*ly*ly - k2*lz*lz - 1.0;
let h = hh*0.5;
let disc = h*h - A*C;
let q = 0.0 - (h + copysign(sqrt(disc), h));
let t0 = q/A;
let t1 = C/q;
let qin = t0 < t1 ? t0 : t1;
let qout = t0 < t1 ? t1 : t0;
let sz0 = z0 - lz;
let sz1 = z1 - lz;
let sa = sz0/dlz;
let sb = sz1/dlz;
let smin = sa < sb ? sa : sb;
let smax = sa < sb ? sb : sa;
let tin = qin > smin ? qin : smin;
let tout = qout < smax ? qout : smax;
ret (disc < 0.0 || tin > tout) ? -1.0e30 : tin
";

pub const BOX_SRC: &str = "\
let dlx = r00*dx + r01*dy + r02*dz;
let dly = r10*dx + r11*dy + r12*dz;
let dlz = r20*dx + r21*dy + r22*dz;

let sx = k0*lx;
let sy = k1*ly;
let sz = k2*lz;
let sdx = k0*dlx;
let sdy = k1*dly;
let sdz = k2*dlz;
let tax0 = (0.0 - 1.0 - sx)/sdx;
let tax1 = (1.0 - sx)/sdx;
let tay0 = (0.0 - 1.0 - sy)/sdy;
let tay1 = (1.0 - sy)/sdy;
let taz0 = (0.0 - 1.0 - sz)/sdz;
let taz1 = (1.0 - sz)/sdz;
let taxn = tax0 < tax1 ? tax0 : tax1;
let taxf = tax0 < tax1 ? tax1 : tax0;
let tayn = tay0 < tay1 ? tay0 : tay1;
let tayf = tay0 < tay1 ? tay1 : tay0;
let tazn = taz0 < taz1 ? taz0 : taz1;
let tazf = taz0 < taz1 ? taz1 : taz0;
let tin = taxn > tayn ? (taxn > tazn ? taxn : tazn)
                      : (tayn > tazn ? tayn : tazn);
let tout = taxf < tayf ? (taxf < tazf ? taxf : tazf)
                      : (tayf < tazf ? tayf : tazf);
ret (tin > tout || tout < 0.0) ? -1.0e30 : tin
";

pub const DISC_SRC: &str = "\
let dlx = r00*dx + r01*dy + r02*dz;
let dly = r10*dx + r11*dy + r12*dz;
let dlz = r20*dx + r21*dy + r22*dz;

let tp = (z0 - lx)/dlz;
let px = lx + tp*dlx;
let py = ly + tp*dly;
let cx = k0*px*px;
let cy = k1*py*py;
let c = cx + cy - 1.0;
ret (tp < 0.5 || c > 0.0) ? -1.0e30 : tp
"; // Table 3's disc row, in the local frame (plane solve + 2D conic test)
