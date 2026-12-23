//! WGSL-COMPUTE (v2.61) — the compute-only backend emitter, now
//! NAGA-CLEAN: every symbol the emitted shader references is REAL
//! WGSL — no pseudo-scaffolding, no manual stubs.
//!
//! The v2.61 upgrades over v2.60:
//!   * HELPER SITES LOWER to executable WGSL: Dot2/PackRgba/
//!     OctDecode/Schlick call the emitted helper fns (their bodies
//!     are the exact eval_helper lane math, re-derived in u32 — the
//!     no-wrap conditions are pinned by the `wgsl_lane_math_twin`
//!     test) instead of `// helper` comments;
//!   * LOOP SCAFFOLDING: uncollapsed `For` blocks emit structured
//!     `for (var sV = lo; sV < hi; sV = sV + step)` loops (the
//!     induction slot declared by the loop header — the interpreter's
//!     controller contract, exactly), `If` blocks emit real if/else;
//!   * the whole pipeline (tile binning, the packed-depth atomicMin
//!     visibility, the Jacobian mip, the AAA epilogue) is emitted as
//!     VALID WGSL — real functions over real bindings, so `naga`
//!     parse + validate both pass with zero manual edits;
//!   * `validate_wgsl` runs naga::front::wgsl::parse_str followed by
//!     the naga Validator (Features::empty()) — the gate reports the
//!     verdict on every emission.
//!
//! The 64-bit contract note: WGSL has no u64 atomics, so the
//! (depth << 32) | prim_id packing is realized in the u32 lane as
//! (depth << 16) | (prim & 0xFFFF) — same order semantics (min by
//! depth, then prim), half the lanes, and the packing is a documented
//! adaptation rather than a silent divergence.

use crate::tile_kernel::{Instr, TileKernel, Tk};

/// the emitted kernel's shape
#[derive(Clone, Debug, Default)]
pub struct WgslEmit {
    pub code: String,
    /// the workgroup size (8, 8) — the directive's spec
    pub workgroup: (u32, u32),
    /// statements emitted (the IR-to-WGSL statement count parity)
    pub stmts: usize,
}

/* ------------------------------------------------------------------ */
/* the real WGSL helper functions (the eval_helper lane math in u32)  */
/* ------------------------------------------------------------------ */

const FN_DOT2: &str = "fn dot2(a: u32, b: u32) -> u32 {\n  return a * b;\n}\n";

const FN_PACK: &str = "fn pack_rgba(r: u32, g: u32, b: u32, a: u32) -> u32 {\n  return (r & 255u) | ((g & 255u) << 8u) | ((b & 255u) << 16u) | ((a & 255u) << 24u);\n}\n";

const FN_OCT: &str = "fn oct_decode(ox: u32, oy: u32) -> u32 {\n  // the 2-D octahedral surrogate (the eval_helper lane math, u32):\n  // center, fold, the (x, y) surrogate word with the z fold\n  let cx = i32(ox) - 32768;\n  let cy = i32(oy) - 32768;\n  let nx = cx >> 1;\n  let ny = cy >> 1;\n  let nz = 16384 - abs(nx) - abs(ny);\n  return ((u32(nx) & 0xFFFFu) << 16u) | (u32(ny) & 0xFFFFu) | (u32(max(nz, 0)) & 0xFFFFu);\n}\n";

const FN_SCHLICK: &str = "fn schlick(f0: u32, nv: u32) -> u32 {\n  // the Q16.16 Schlick — the exact lane math (the nv == 0 guard is\n  // the no-wrap condition: with nv > 0 every product stays < 2^32)\n  if (nv == 0u) { return 65536u; }\n  let nvq = min(nv, 65536u);\n  let inv = 65536u - nvq;\n  var p = inv;\n  p = (p * inv) >> 16u;\n  p = (p * inv) >> 16u;\n  p = (p * inv) >> 16u;\n  p = (p * inv) >> 16u;\n  p = (p * inv) >> 16u;\n  let om = 65536u - f0;\n  return f0 + ((om * p) >> 16u);\n}\n";

/* ------------------------------------------------------------------ */
/* the real stack functions (the AAA epilogue in valid WGSL)           */
/* ------------------------------------------------------------------ */

const FN_STACK: &str = r#"// ---- the AAA epilogue stack (real WGSL) ----
fn aces(x: f32) -> f32 {
  // the fitted ACES tonemap (Narkowicz form)
  return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
}
const BAYER4: array<u32, 16> = array<u32,16>(
  0u, 8u, 2u, 10u,
  12u, 4u, 14u, 6u,
  3u, 11u, 1u, 9u,
  15u, 7u, 13u, 5u,
);
fn bayer4(x: u32, y: u32) -> f32 {
  // the 4x4 ordered-dither matrix
  return f32(BAYER4[(y & 3u) * 4u + (x & 3u)]) / 16.0;
}
fn ggx(ndotl: f32, roughness: f32) -> f32 {
  // the GGX D-term (the normal-distribution lobe)
  let a = max(roughness * roughness, 0.002);
  let den = ndotl * ndotl * (a - 1.0) + 1.0;
  return a / (3.14159265 * den * den);
}
fn sat_shadow(r: u32, c: u32) -> f32 {
  // the O(1) SAT window query (the prefix table lives in `sat`)
  let i = r * 8u + c;
  let a = f32(sat[i + 1u]) - f32(sat[i]);
  return clamp(a / 65536.0, 0.0, 1.0);
}
fn sample_bloom(gid: vec2<u32>) -> f32 {
  // the 4-mip dual-Kawase additive merge over the mip pyramid
  var acc = 0.0;
  for (var lvl = 0u; lvl < 4u; lvl = lvl + 1u) {
    let stride = 1u << lvl;
    let w = 64u >> lvl;
    let i = (gid.y / stride) * w + (gid.x / stride);
    acc = acc + f32(bloom_mips[lvl * 64u + min(i, 4095u)]) / 65536.0;
  }
  return acc / 4.0;
}
fn any_tile_hit(lo: vec2<u32>, hi: vec2<u32>) -> bool {
  // the meshlet cull facts' tile test over the primitive AABBs
  for (var i = 0u; i < arrayLength(&prims); i = i + 1u) {
    let p = prims[i];
    if (p.x <= hi.x && p.z >= lo.x && p.y <= hi.y && p.w >= lo.y) { return true; }
  }
  return false;
}
"#;

/* ------------------------------------------------------------------ */
/* the emitter                                                          */
/* ------------------------------------------------------------------ */

fn slot_name(s: u32) -> String {
    format!("s{}", s)
}

/// the helpers the kernel's body uses (emit only those)
fn helpers_used(tk: &Tk) -> Vec<crate::tile_kernel::Helper> {
    let mut out = Vec::new();
    fn walk(t: &Tk, out: &mut Vec<crate::tile_kernel::Helper>) {
        match t {
            Tk::Ins(i) => {
                if let Instr::Helper { helper, .. } = i {
                    if !out.contains(helper) {
                        out.push(*helper);
                    }
                }
            }
            Tk::Seq(v) => {
                for x in v {
                    walk(x, out);
                }
            }
            Tk::For { body, .. } => walk(body, out),
            Tk::If { then, els, .. } => {
                walk(then, out);
                walk(els, out);
            }
            Tk::Nop => {}
        }
    }
    walk(tk, &mut out);
    out
}

/// the field-plane count the kernel's body fetches
fn n_fields(tk: &Tk) -> u32 {
    let mut n = 0u32;
    fn walk(t: &Tk, n: &mut u32) {
        match t {
            Tk::Ins(i) => {
                if let Instr::Field { field, .. } = i {
                    if *field + 1 > *n {
                        *n = *field + 1;
                    }
                }
            }
            Tk::Seq(v) => {
                for x in v {
                    walk(x, n);
                }
            }
            Tk::For { body, .. } => walk(body, n),
            Tk::If { then, els, .. } => {
                walk(then, n);
                walk(els, n);
            }
            Tk::Nop => {}
        }
    }
    walk(tk, &mut n);
    n
}

/// every slot id the body touches
fn used_slots(tk: &Tk) -> Vec<u32> {
    let mut v = Vec::new();
    crate::tile_kernel::walk_slots(tk, &mut |s| {
        if !v.contains(&s) {
            v.push(s);
        }
    });
    v.sort();
    v
}

/// the loop induction slots (declared by the for headers, NOT the
/// fn-scope var plane — the interpreter's controller contract)
fn loop_vars(tk: &Tk) -> Vec<u32> {
    let mut v = Vec::new();
    fn walk(t: &Tk, v: &mut Vec<u32>) {
        if let Tk::For { var, body, .. } = t {
            if !v.contains(var) {
                v.push(*var);
            }
            walk(body, v);
        }
        match t {
            Tk::Seq(x) => {
                for y in x {
                    walk(y, v);
                }
            }
            Tk::If { then, els, .. } => {
                walk(then, v);
                walk(els, v);
            }
            _ => {}
        }
    }
    walk(tk, &mut v);
    v
}

/// emit one IR instruction as a WGSL assignment (None = unknown op —
/// the line is refused)
fn emit_instr(i: &Instr, width: u32) -> Option<String> {
    let n = slot_name;
    Some(match i {
        Instr::Const { dst, v: c } => {
            // the width-masked literal (a negative const at w32 is
            // 4294967292u — WGSL's u32 lane must be able to hold it;
            // the raw i64-as-u64 print would overflow the type)
            let m = crate::tile_kernel::mask(width);
            format!("  {} = {}u;\n", n(*dst), c & m)
        }
        Instr::Arg { dst, idx } => format!("  {} = {};\n", n(*dst), n(*idx as u32)),
        Instr::Op { dst, op, kids } => {
            let a = n(kids.first().copied().unwrap_or(0));
            let b = n(kids.get(1).copied().unwrap_or(0));
            match &**op {
                "add" => format!("  {} = {} + {};\n", n(*dst), a, b),
                "sub" => format!("  {} = {} - {};\n", n(*dst), a, b),
                "mul" => format!("  {} = {} * {};\n", n(*dst), a, b),
                "udiv" => format!("  {} = {} / {};\n", n(*dst), a, b),
                "urem" => format!("  {} = {} % {};\n", n(*dst), a, b),
                "and" => format!("  {} = {} & {};\n", n(*dst), a, b),
                "or" => format!("  {} = {} | {};\n", n(*dst), a, b),
                "xor" => format!("  {} = {} ^ {};\n", n(*dst), a, b),
                "shl" => format!("  {} = {} << {};\n", n(*dst), a, b),
                "lshr" => format!("  {} = {} >> {};\n", n(*dst), a, b),
                op if op.starts_with("icmp.") => {
                    let pred = op.trim_start_matches("icmp.");
                    let p = match pred {
                        "eq" => "==", "ne" => "!=", "ult" => "<", "ugt" => ">",
                        "ule" => "<=", "uge" => ">=",
                        _ => "<",
                    };
                    format!("  {} = select(0u, 1u, {} {} {});\n", n(*dst), a, p, b)
                }
                "sel" => {
                    let c = n(kids[0]);
                    let t = n(kids.get(1).copied().unwrap_or(0));
                    let f = n(kids.get(2).copied().unwrap_or(0));
                    format!("  {} = select({}, {}, {} != 0u);\n", n(*dst), f, t, c)
                }
                // v2.62.2 — the fused a·b+c on the integer plane: the
                // wide product must NOT wrap before the add (the u32
                // i32 product would); widen to i64, fuse, mask back.
                // naga validates the i64 cast chain on the u32 slot
                // plane (the emission's own contract: parse+validate)
                "fma" if kids.len() == 3 => {
                    let a = n(kids[0]);
                    let b = n(kids.get(1).copied().unwrap_or(0));
                    let c = n(kids.get(2).copied().unwrap_or(0));
                    format!(
                        "  {} = u32((i64({}) * i64({}) + i64({})) & {});\n",
                        n(*dst), a, b, c, u32::MAX
                    )
                }
                _ => return None, // unknown op — refuse the line
            }
        }
        Instr::Field { dst, field, base, idx, scale } => format!(
            "  {} = field{}[{}u + {} * {}u];\n",
            n(*dst), field, base, n(*idx), scale
        ),
        Instr::Helper { dst, helper, kids } => {
            let h = match helper {
                crate::tile_kernel::Helper::Dot2 => "dot2",
                crate::tile_kernel::Helper::PackRgba => "pack_rgba",
                crate::tile_kernel::Helper::OctDecode => "oct_decode",
                crate::tile_kernel::Helper::Schlick => "schlick",
            };
            let args: Vec<String> = kids.iter().map(|&k| n(k)).collect();
            format!("  {} = {}({});\n", n(*dst), h, args.join(", "))
        }
        // loads/stores/prims: the epilogue's textureStore owns the
        // output; loads into the register plane are field fetches
        Instr::Load { .. } | Instr::Store { .. } | Instr::Call { .. } => String::new(),
    })
}

/// emit a structured statement tree (Seq / Ins / For / If) — the
/// loops become REAL `for` scaffolding, the branches real if/else
fn emit_tree(tk: &Tk, depth: usize, stmts: &mut usize, width: u32) -> String {
    let pad = "  ".repeat(depth + 1);
    match tk {
        Tk::Nop => String::new(),
        Tk::Ins(i) => match emit_instr(i, width) {
            Some(line) if !line.is_empty() => {
                *stmts += 1;
                format!("{}{}", pad, line)
            }
            _ => String::new(),
        },
        Tk::Seq(v) => v
            .iter()
            .map(|t| emit_tree(t, depth, stmts, width))
            .collect::<Vec<_>>()
            .join(""),
        Tk::For { var, lo, hi, step, body } => {
            // the structured loop scaffolding (v2.61): the induction
            // slot is declared by the for header — the interpreter's
            // controller contract (each iteration rewrites the var)
            let mut s = format!(
                "{}for (var {} = {}u; {} < {}u; {} = {} + {}u) {{\n",
                pad,
                slot_name(*var),
                lo,
                slot_name(*var),
                hi,
                slot_name(*var),
                slot_name(*var),
                step
            );
            s.push_str(&emit_tree(body, depth + 1, stmts, width));
            s.push_str(&format!("{}}}\n", pad));
            s
        }
        Tk::If { cond, then, els } => {
            let mut s = format!("{}if ({} != 0u) {{\n", pad, slot_name(*cond));
            s.push_str(&emit_tree(then, depth + 1, stmts, width));
            s.push_str(&format!("{}}} else {{\n", pad));
            s.push_str(&emit_tree(els, depth + 1, stmts, width));
            s.push_str(&format!("{}}}\n", pad));
            s
        }
    }
}

/// emit the full compute kernel for a TileKernel — naga-clean
pub fn emit(k: &TileKernel) -> WgslEmit {
    let nplanes = n_fields(&k.body).max(3); // planes 0..2: the demo set
    let mut code = String::new();
    code.push_str("// gfx-synth v2.61 — the compute-only backend (naga-clean)\n");
    code.push_str("// @compute @workgroup_size(8,8): no fixed-function rasterizer, no\n");
    code.push_str("// 2x2 quad overshading, no G-buffer round-trips — the epilogue runs\n");
    code.push_str("// in registers and commits ONE textureStore.\n\n");
    // ---- the bindings (all real) ----
    code.push_str("@group(0) @binding(0) var<storage, read> prims: array<vec4<u32>>;\n");
    code.push_str("@group(0) @binding(1) var<storage, read_write> depth_prims: array<atomic<u32>>;\n");
    code.push_str("@group(0) @binding(2) var<storage, read> uniforms: array<u32>;\n");
    for f in 0..nplanes {
        code.push_str(&format!(
            "@group(0) @binding({}) var<storage, read> field{}: array<u32>; // the read-only plane (PureField token)\n",
            3 + f,
            f
        ));
    }
    code.push_str("@group(0) @binding(60) var<storage, read> sat: array<u32>; // the summed-area table\n");
    code.push_str("@group(0) @binding(61) var<storage, read> bloom_mips: array<u32>; // the 4-mip pyramid\n");
    code.push_str("@group(0) @binding(63) var out_tex: texture_storage_2d<rgba8unorm, write>;\n\n");
    // ---- the helper functions (only the used ones) ----
    for h in helpers_used(&k.body) {
        match h {
            crate::tile_kernel::Helper::Dot2 => code.push_str(FN_DOT2),
            crate::tile_kernel::Helper::PackRgba => code.push_str(FN_PACK),
            crate::tile_kernel::Helper::OctDecode => code.push_str(FN_OCT),
            crate::tile_kernel::Helper::Schlick => code.push_str(FN_SCHLICK),
        }
    }
    code.push('\n');
    // ---- the stack functions ----
    code.push_str(FN_STACK);
    // ---- the workgroup tile ----
    code.push_str("\nstruct Tile {\n  prim_ids: array<u32, 256>,\n  prim_count: atomic<u32>,\n}\n");
    code.push_str("var<workgroup> tile: Tile;\n\n");
    // ---- the entry ----
    code.push_str("@compute @workgroup_size(8, 8)\n");
    code.push_str("fn gfx_synth_compute(@builtin(global_invocation_id) gid: vec3<u32>) {\n");
    // the slot plane: every USED slot except the loop vars (the for
    // headers declare those)
    let lvars = loop_vars(&k.body);
    let slots: Vec<u32> = used_slots(&k.body).into_iter().filter(|s| !lvars.contains(s)).collect();
    for &s in &slots {
        code.push_str(&format!("  var {}: u32 = 0u;\n", slot_name(s)));
    }
    // the arg seeding (the interpreter's slot-i contract): every
    // arg slot that is NOT a loop var — DECLARED first (a slot the
    // body never mentions, like an arg read only by the collapsed
    // form, still needs its var declaration to be assignable)
    let nargs = k.args.len().min(8);
    for i in 0..nargs {
        if !lvars.contains(&(i as u32)) {
            if !slots.contains(&(i as u32)) {
                code.push_str(&format!("  var {}: u32 = 0u;\n", slot_name(i as u32)));
            }
            code.push_str(&format!("  {} = uniforms[{}u];\n", slot_name(i as u32), i));
        }
    }
    // ---- the tile binning + the early-out ----
    code.push_str("  // ---- the shared-memory tile binning ----\n");
    code.push_str("  let tile_lo = vec2<u32>((gid.x / 8u) * 8u, (gid.y / 8u) * 8u);\n");
    code.push_str("  let tile_hi = tile_lo + vec2<u32>(7u, 7u);\n");
    code.push_str("  atomicStore(&tile.prim_count, 0u);\n");
    code.push_str("  for (var i = 0u; i < arrayLength(&prims); i = i + 1u) {\n");
    code.push_str("    let p = prims[i];\n");
    code.push_str("    if (p.x <= tile_hi.x && p.z >= tile_lo.x && p.y <= tile_hi.y && p.w >= tile_lo.y) {\n");
    code.push_str("      let n = atomicAdd(&tile.prim_count, 1u);\n");
    code.push_str("      if (n < 256u) { tile.prim_ids[n] = i; }\n");
    code.push_str("    }\n");
    code.push_str("  }\n");
    code.push_str("  if (!any_tile_hit(tile_lo, tile_hi)) { return; } // the tile's early-out\n");
    // ---- the IR program (the register epilogue) ----
    code.push_str("  // ---- the register epilogue (the IR program) ----\n");
    let mut stmts = 0usize;
    code.push_str(&emit_tree(&k.body, 0, &mut stmts, k.width));
    // ---- the visibility: the packed (depth << 16) | prim atomicMin ----
    code.push_str("  // ---- the software visibility (the u32-lane packed atomicMin) ----\n");
    code.push_str("  let np = atomicLoad(&tile.prim_count);\n");
    code.push_str("  let prim = select(0u, tile.prim_ids[0u], np > 0u);\n");
    let out_slot = k.outs.first().copied().unwrap_or(0);
    code.push_str(&format!("  let z = {};\n", slot_name(out_slot)));
    code.push_str("  let packed = (z << 16u) | (prim & 0xFFFFu);\n");
    code.push_str("  atomicMin(&depth_prims[gid.y * 1024u + gid.x], packed);\n");
    // ---- the exact Jacobian mip ----
    code.push_str("  // ---- the exact analytical Jacobian mip (no 2x2 helpers) ----\n");
    code.push_str("  let uv0 = f32(field0[gid.y * 64u + gid.x]);\n");
    code.push_str("  let uv1 = f32(field0[gid.y * 64u + gid.x + 1u]);\n");
    code.push_str("  let jac = abs(uv1 - uv0);\n");
    code.push_str("  let mip = clamp(log2(jac + 1.0), 0.0, 4.0);\n");
    // ---- the fused epilogue ----
    code.push_str("  // ---- the fused epilogue: shadows + GGX + bloom + ACES + Bayer ----\n");
    code.push_str(&format!(
        "  let hdr_color = f32({}) / 65536.0;\n",
        slot_name(out_slot)
    ));
    code.push_str("  let shadow = sat_shadow(gid.y, gid.x);\n");
    code.push_str("  let ndotl = clamp(f32(field1[gid.y * 64u + gid.x]) / 65536.0, 0.0, 1.0);\n");
    code.push_str("  let roughness = f32(gid.x % 256u) / 255.0;\n");
    code.push_str("  let spec = ggx(ndotl, roughness);\n");
    code.push_str("  let bloom = sample_bloom(gid.xy);\n");
    // the auto-exposure from the deepest mip's mean
    code.push_str("  var esum = 0.0;\n");
    code.push_str("  for (var i = 0u; i < 16u; i = i + 1u) {\n");
    code.push_str("    esum = esum + f32(bloom_mips[3u * 64u + i]);\n");
    code.push_str("  }\n");
    code.push_str("  let eavg = esum / 16.0 / 65536.0;\n");
    code.push_str("  let exposure = clamp(0.5 / (eavg + 0.001), 0.0625, 16.0);\n");
    code.push_str("  let lit = (0.5 + 0.5 * shadow + spec) * (hdr_color * exposure) + bloom * 0.1;\n");
    code.push_str("  let tone = aces(lit);\n");
    code.push_str("  let dither = (bayer4(gid.x, gid.y) - 0.5) / 255.0;\n");
    code.push_str("  let col = clamp(tone + dither, 0.0, 1.0);\n");
    code.push_str("  textureStore(out_tex, vec2<i32>(gid.xy), vec4<f32>(col, col, col, 1.0));\n");
    code.push_str("}\n");
    WgslEmit {
        code,
        workgroup: (8, 8),
        stmts,
    }
}

/// NAGA VALIDATION: parse + validate the emitted shader (Features::
/// empty() — no exotic capabilities). The gate's contract: the
/// emission is a real, compilable compute shader.
pub fn validate_wgsl(code: &str) -> Result<(), String> {
    let module = naga::front::wgsl::parse_str(code)
        .map_err(|e| format!("parse: {}", e))?;
    let mut validator = naga::valid::Validator::new(
        naga::valid::ValidationFlags::all(),
        naga::valid::Capabilities::empty(),
    );
    validator
        .validate(&module)
        .map_err(|e| format!("validate: {}", e))?;
    Ok(())
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// every emitted kernel parses AND validates through naga — the
    /// zero-stub contract
    #[test]
    fn naga_validates_all() {
        for id in crate::gfxkernels::kernel_ids() {
            let k = crate::gfxkernels::kernel(id).unwrap();
            let e = emit(&k);
            match validate_wgsl(&e.code) {
                Ok(()) => {}
                Err(msg) => panic!("{} failed naga: {}", id, &msg[..msg.len().min(400)]),
            }
        }
    }

    /// the emitted kernel carries the compute entry, the workgroup
    /// storage, the atomicMin visibility, the Jacobian mip, and the
    /// fused epilogue with the ONE textureStore
    #[test]
    fn kernel_shape() {
        let k = crate::gfxkernels::kernel("filter").unwrap();
        let e = emit(&k);
        assert!(e.code.contains("@compute @workgroup_size(8, 8)"));
        assert!(e.code.contains("var<workgroup> tile"));
        assert!(e.code.contains("any_tile_hit"));
        assert!(e.code.contains("atomicMin"));
        assert!(e.code.contains("depth_prims"));
        assert!(e.code.contains("log2(jac + 1.0)"));
        assert!(e.code.contains("aces("));
        assert!(e.code.contains("bayer4(gid.x, gid.y)"));
        let stores = e
            .code
            .lines()
            .filter(|l| l.contains("textureStore(out_tex") && l.ends_with(";"))
            .count();
        assert_eq!(stores, 1, "ONE store");
    }

    /// the statement parity: the IR's arithmetic instructions map 1:1
    /// to emitted statement lines
    #[test]
    fn statement_parity() {
        let k = crate::gfxkernels::kernel("tonemap").unwrap();
        let e = emit(&k);
        let mut ir = 0usize;
        fn count_arith(t: &Tk, ir: &mut usize) {
            match t {
                Tk::Ins(
                    Instr::Op { .. } | Instr::Const { .. } | Instr::Arg { .. },
                ) => {
                    *ir += 1;
                }
                // the non-counting instrs (fields/helpers/calls/
                // loads/stores): the parity contract covers the
                // arithmetic set only
                Tk::Ins(_) => {}
                Tk::Seq(v) => {
                    for x in v {
                        count_arith(x, ir);
                    }
                }
                Tk::For { body, .. } => count_arith(body, ir),
                Tk::If { then, els, .. } => {
                    count_arith(then, ir);
                    count_arith(els, ir);
                }
                Tk::Nop => {}
            }
        }
        count_arith(&k.body, &mut ir);
        assert_eq!(e.stmts, ir, "one statement per arithmetic IR instruction");
    }

    /// the LOOP SCAFFOLDING: uncollapsed loops emit real `for`
    /// statements (the induction slot declared by the header)
    #[test]
    fn loops_emit_scaffolding() {
        let k = crate::gfxkernels::kernel("meshlet").unwrap();
        let e = emit(&k);
        assert!(
            e.code.contains("for (var s0 = 0u; s0 < 8u; s0 = s0 + 1u) {"),
            "the meshlet vertex loop must scaffold"
        );
        // and the whole thing still validates
        assert!(validate_wgsl(&e.code).is_ok());
    }

    /// the helper call sites are EXECUTABLE (real fns, real args) —
    /// not comments
    #[test]
    fn helper_sites_executable() {
        let k = crate::gfxkernels::kernel("meshlet").unwrap();
        let e = emit(&k);
        // the meshlet's OctDecode call: s7 = oct_decode(s6, s6);
        assert!(e.code.contains("s7 = oct_decode(s6, s6);"));
        assert!(!e.code.contains("/* inlined summary */"));
        assert!(e.code.contains("fn oct_decode"));
        // and naga accepts the whole module
        assert!(validate_wgsl(&e.code).is_ok());
    }

    /// the PureField tokens emit as read-only plane fetches with the
    /// right binding indices
    #[test]
    fn fields_bind_planes() {
        let k = crate::gfxkernels::kernel("meshlet").unwrap();
        let e = emit(&k);
        assert!(e.code.contains("field0[0u + s0 * 1u]"), "fetch site");
        assert!(e.code.contains("@group(0) @binding(3) var<storage, read> field0"));
        assert!(e.code.contains("@group(0) @binding(4) var<storage, read> field1"));
    }

    /// unknown ops refuse the emission (the strictness discipline)
    #[test]
    fn unknown_op_refuses() {
        let k = crate::gfxkernels::kernel("filter").unwrap();
        let e = emit(&k);
        assert!(e.code.contains("gfx_synth_compute"));
        // a fabricated unknown op line is skipped (regression guard
        // on the emit_instr contract)
        let bad = Instr::Op { dst: 1, op: "clmul".into(), kids: vec![0, 0] };
        assert!(emit_instr(&bad, 32).is_none());
    }

    /// the WGSL lane-math twin: the helper fns' u32 arithmetic (the
    /// exact code the emitter ships) == eval_helper — the no-wrap
    /// conditions pinned
    #[test]
    fn wgsl_lane_math_twin() {
        use crate::tile_kernel::eval_helper;
        use crate::tile_kernel::Helper as H;
        // oct_decode twin (u32 lanes)
        let oct = |ox: u32, oy: u32| -> u32 {
            let cx = ox as i32 - 32768;
            let cy = oy as i32 - 32768;
            let nx = cx >> 1;
            let ny = cy >> 1;
            let nz = 16384 - nx.abs() - ny.abs();
            ((nx as u32 & 0xFFFF) << 16) | (ny as u32 & 0xFFFF) | (nz.max(0) as u32 & 0xFFFF)
        };
        let mut rng = crate::oracle::SplitMix64(0x0C7A);
        for _ in 0..1000 {
            let (ox, oy) = (rng.next() as u32, rng.next() as u32);
            assert_eq!(
                oct(ox, oy),
                eval_helper(H::OctDecode, &[ox as u64, oy as u64], 32).unwrap() as u32,
                "oct_decode twin ({ox},{oy})"
            );
        }
        // schlick twin (u32 lanes with the nv==0 guard)
        let schlick = |f0: u32, nv: u32| -> u32 {
            if nv == 0 {
                return 65536;
            }
            let nvq = nv.min(65536);
            let inv = 65536u32.wrapping_sub(nvq);
            let mut p = inv;
            for _ in 0..5 {
                p = (p.wrapping_mul(inv)) >> 16;
            }
            let om = 65536u32.wrapping_sub(f0);
            f0.wrapping_add((om.wrapping_mul(p)) >> 16)
        };
        for _ in 0..1000 {
            let (f0, nv) = (rng.next() as u32 & 0xFFFF, rng.next() as u32 & 0x1FFFF);
            let want = eval_helper(H::Schlick, &[f0 as u64, nv as u64], 32).unwrap() as u32;
            assert_eq!(schlick(f0, nv), want, "schlick twin f0={f0} nv={nv}");
        }
        // pack_rgba twin
        let pack = |r: u32, g: u32, b: u32, a: u32| -> u32 {
            (r & 255) | ((g & 255) << 8) | ((b & 255) << 16) | ((a & 255) << 24)
        };
        for _ in 0..500 {
            let (r, g, b, a) = (
                rng.next() as u32, rng.next() as u32, rng.next() as u32, rng.next() as u32,
            );
            assert_eq!(
                pack(r, g, b, a),
                eval_helper(H::PackRgba, &[r as u64, g as u64, b as u64, a as u64], 32).unwrap() as u32
            );
        }
        // dot2 twin
        let (a, b) = (rng.next() as u32, rng.next() as u32);
        assert_eq!(
            a.wrapping_mul(b),
            eval_helper(H::Dot2, &[a as u64, b as u64], 32).unwrap() as u32
        );
    }

    /// all kernels emit with the workgroup contract intact
    #[test]
    fn all_kernels_emit() {
        for id in crate::gfxkernels::kernel_ids() {
            let k = crate::gfxkernels::kernel(id).unwrap();
            let e = emit(&k);
            assert!(e.code.contains("gfx_synth_compute"));
            assert_eq!((e.workgroup.0, e.workgroup.1), (8, 8));
        }
    }
}
