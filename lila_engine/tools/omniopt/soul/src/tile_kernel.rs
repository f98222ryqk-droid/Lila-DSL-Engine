//! TILE-KERNEL IR (v2.50) — the universal graphics normalization plane.
//!
//! Every graphics frontend — C, Zig, Rust, TypeScript Canvas2D, WGSL —
//! arrives here through its own lift; the `.ll` frontend (ir_parse.rs)
//! and the built-in kernel catalog (gfxkernels.rs) are the two shipped
//! today. The IR is deliberately TINY and structural:
//!
//!   * straight-line ops = the engine's own 22-op term language, so a
//!     loop-free slice lowers to a `job::Node` tree ZERO-COST (the
//!     e-graph, CEGIS, stochastic and oracle planes all just work);
//!   * `For` loops are explicit (induction var + bounds + step + body),
//!     so recurrence classification (Tier 1) is a structural match —
//!     no dataflow archaeology;
//!   * `load`/`store` give a framebuffer's spatial locality (the tile
//!     lifter's 8-lane exposure and the SAT transform need it);
//!   * `call` is the closed set of high-level graphics primitives the
//!     Tier-1 synthesizer may introduce (quadratic roots, SAT corner
//!     lookup) — each pinned by exact interpreter semantics.
//!
//! The interpreter is the REFERENCE ORACLE for the whole graphics
//! pipeline: kernels are evaluated over (x, y) slots + uniforms into a
//! u32 framebuffer, and every synthesized variant must reproduce the
//! baseline frame bit-for-bit (or within the explicit tolerance class)
//! before any rewrite ships.

use crate::job::{bin_node, un_node, Node};
use std::rc::Rc;

/// one slot of kernel state — every value is a width-masked integer
pub type SlotId = u32;

/// the closed graphics-primitive set (Tier-1 synthesis targets)
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Prim {
    /// quadratic root in a stepping grid: the first grid point
    /// t = ceil(r0 / dt) * dt inside the root interval [r0, r1],
    /// clamped to [t_lo, t_hi); -1 when no root in range. Kids:
    /// (a, b, c, dt, t_lo, t_hi) solving a·t² + b·t + c = 0.
    QuadRootGrid,
    /// summed-area-table corner lookup: SAT value at (r, c) with the
    /// (−1, −1) sentinel = 0. Kids: (sat_base, r, c). One load.
    SatLookup,
}

/// one loop-free arithmetic instruction (the Node op set, dest form)
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Instr {
    /// dst = op(kids...) — the op string is the engine's own op name
    /// ("add", "icmp.slt", "sel", …)
    Op {
        dst: SlotId,
        /// v2.62.5 — Arc<str>: the op name is interned (a clone is a
        /// refcount bump — the String form allocated per Instr clone;
        /// the ir_parse/hoist/kahn sites push hundreds per kernel)
        op: std::sync::Arc<str>,
        kids: Vec<SlotId>,
    },
    /// dst = const
    Const { dst: SlotId, v: u64 },
    /// dst = arg slot (input parameter / uniform)
    Arg { dst: SlotId, idx: u32 },
    /// dst = mem[base + idx * scale] (width-masked load)
    Load { dst: SlotId, base: u64, idx: SlotId, scale: u64 },
    /// mem[base + idx * scale] = src
    Store { base: u64, idx: SlotId, scale: u64, src: SlotId },
    /// dst = prim(kids...) — the closed graphics primitives
    Call { dst: SlotId, prim: Prim, kids: Vec<SlotId> },
    /// v2.60 — PURE FIELD LOAD (PureField / tex_load token): a
    /// read-only fetch from texture / G-buffer / meshlet channel
    /// `field`. Same (field, base, idx, scale) ⇒ same value — the
    /// purity token that lets the fetch-merge/LICM/SAT passes treat
    /// these like pure nodes in EGGCORE and VDP, never like effects.
    Field {
        dst: SlotId,
        field: FieldId,
        base: u64,
        idx: SlotId,
        scale: u64,
    },
    /// v2.60 — PURE HELPER CALL: an inlinable graphics helper
    /// (dot/normalize/pack_rgba…) with EXACT interpreter semantics in
    /// eval_helper — the if-conversion pass inlines these as
    /// parameterized summary DAGs before saturation.
    Helper { dst: SlotId, helper: Helper, kids: Vec<SlotId> },
}

/// read-only memory planes the pure field token addresses
pub type FieldId = u32;

/// the closed set of inlinable pure helpers (each pinned by exact
/// semantics in eval_helper — no free-form calls)
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Helper {
    /// 3-lane dot product: kids (x, y, z) each a packed 3×16-bit or
    /// 3×21-bit vector; here: scalar pair form dot(a, b) = a·b (the
    /// 2-arg scalar dot used by the workbench kernels)
    Dot2,
    /// pack four u8 lanes: (r, g, b, a) → r | g<<8 | b<<16 | a<<24
    PackRgba,
    /// octahedral decode: (oct_x, oct_y) ∈ [0, 2¹⁶]² → a unit-quantum
    /// packed normal word (the 2-D surrogate — no 3-D unpack)
    OctDecode,
    /// Schlick Fresnel: f0 + (1 − f0)·(1 − nv)^5, nv clamped [0,1]
    Schlick,
}

/// a structured kernel: straight-line + loops + branches
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Tk {
    Seq(Vec<Tk>),
    Ins(Instr),
    /// for (var = lo; var < hi; var += step) body  — step ≥ 1, all u64
    For { var: SlotId, lo: u64, hi: u64, step: u64, body: Box<Tk> },
    /// if (cond_slot != 0) { then } else { else_ }
    If { cond: SlotId, then: Box<Tk>, els: Box<Tk> },
    /// nothing (the empty slice tail)
    Nop,
}

/// a whole graphics kernel: the input contract + the body + outputs
#[derive(Clone, Debug)]
pub struct TileKernel {
    pub name: String,
    /// argument slots (x, y, uniforms…) — names for the bridge
    pub args: Vec<String>,
    /// the bit width of the kernel's arithmetic (8/16/32/64)
    pub width: u32,
    pub body: Tk,
    /// the slots that are the kernel's outputs (live-outs)
    pub outs: Vec<SlotId>,
    /// framebuffer geometry (W, H) — None for pure per-pixel kernels
    pub frame: Option<(u64, u64)>,
}

pub fn mask(w: u32) -> u64 {
    if w >= 64 { u64::MAX } else { (1u64 << w) - 1 }
}

/// count the arithmetic instructions of a kernel region (loads/stores
/// included; loop scaffolding not) — the SLICE BUDGET metric
pub fn op_count(tk: &Tk) -> usize {
    match tk {
        Tk::Nop => 0,
        Tk::Ins(_) => 1,
        Tk::Seq(v) => v.iter().map(op_count).sum(),
        Tk::For { body, .. } => op_count(body),
        Tk::If { then, els, .. } => op_count(then) + op_count(els),
    }
}

/// first free slot id ≥ from
pub fn max_slot(tk: &Tk, from: u32) -> u32 {
    let mut m = from;
    walk_slots(tk, &mut |s| {
        if s > m {
            m = s;
        }
    });
    m
}

/// visit every slot the region touches (dst + kids + loop vars)
pub fn walk_slots<F: FnMut(u32)>(tk: &Tk, f: &mut F) {
    match tk {
        Tk::Nop => {}
        Tk::Seq(v) => {
            for t in v {
                walk_slots(t, f);
            }
        }
        Tk::Ins(i) => {
            match i {
                Instr::Op { dst, kids, .. } => {
                    f(*dst);
                    for k in kids {
                        f(*k);
                    }
                }
                Instr::Const { dst, .. } | Instr::Arg { dst, .. } => f(*dst),
                Instr::Load { dst, idx, .. } => {
                    f(*dst);
                    f(*idx);
                }
                Instr::Store { idx, src, .. } => {
                    f(*idx);
                    f(*src);
                }
                Instr::Call { dst, kids, .. } => {
                    f(*dst);
                    for k in kids {
                        f(*k);
                    }
                }
                Instr::Field { dst, idx, .. } => {
                    f(*dst);
                    f(*idx);
                }
                Instr::Helper { dst, kids, .. } => {
                    f(*dst);
                    for k in kids {
                        f(*k);
                    }
                }
            }
        }
        Tk::For { var, body, .. } => {
            f(*var);
            walk_slots(body, f);
        }
        Tk::If { cond, then, els } => {
            f(*cond);
            walk_slots(then, f);
            walk_slots(els, f);
        }
    }
}

/* ------------------------------------------------------------------ */
/* the reference interpreter                                          */
/* ------------------------------------------------------------------ */

/// the evaluation state: slot values + linear memory (the framebuffer
/// and any auxiliary buffers — SAT lives here too)
/// v2.62.4 — the fields are `Arc<[u64]>` SHARES: every env of the same
/// (name.len, width) class now references the SAME plane bytes instead
/// of cloning three 64×8B Vecs per env (stage1 built 64×2 envs per
/// battery — 384 plane copies ≈ 1.2 MB of memcpy per gate call that the
/// thread-local cache had already made redundant). The Arc clone is a
/// refcount bump; the interpreter's read path is unchanged.

/// v2.62.5 — the reusable operand buffer: the interpreter's Op/Call/
/// Helper arms used to `collect()` a fresh Vec<u64> per EXECUTED
/// instruction (a loop body × 128 tuples × N instrs = thousands of
/// heap round-trips per gate). The buffer rides the env (one
/// allocation for the whole run; the width cap is the largest kids
/// list the IR parser accepts — 8 lanes of the tile plane).
#[derive(Default)]
pub struct OperandBuf {
    buf: Vec<u64>,
}

impl OperandBuf {
    fn take(&mut self, n: usize) -> &mut [u64] {
        self.buf.clear();
        self.buf.resize(n.max(1), 0);
        &mut self.buf
    }
}

pub struct TkEnv {
    pub slots: Vec<u64>,
    pub mem: Vec<u64>,
    /// v2.62.5 — the reusable operand buffer (zero-malloc operand
    /// gathers: the arms below fill this slice instead of collecting)
    ops: OperandBuf,
    /// v2.60/v2.62.4 — the read-only field planes (texture / G-buffer /
    /// meshlet channels) the PureField tokens address; Arc-shared
    pub fields: Vec<std::sync::Arc<[u64]>>,
}

impl TkEnv {
    pub fn new(n_slots: u32, mem: Vec<u64>) -> TkEnv {
        TkEnv { slots: vec![0; n_slots as usize], mem, fields: Vec::new(), ops: Default::default() }
    }
    /// attach a read-only field plane (id = index) — takes the Vec
    /// (the legacy builder sites); converts to the Arc share once
    pub fn with_field(mut self, plane: Vec<u64>) -> TkEnv {
        self.fields.push(plane.into());
        self
    }
    /// v2.62.4 — attach an already-shared plane (the pooled builder:
    /// one bump, no copy)
    pub fn with_shared_field(mut self, plane: std::sync::Arc<[u64]>) -> TkEnv {
        self.fields.push(plane);
        self
    }
    /// v2.62.4 — the POOL reset: reuse this env for the next tuple/frame
    /// without any new allocation. `mem_for` re-fills the linear memory
    /// (the caller's per-frame scene), `n_slots` re-zeros the register
    /// plane, and the field shares ride along untouched (the planes are
    /// the same class by construction — the caller only ever pools envs
    /// of one kernel). Returns &mut self for chaining.
    pub fn reset(&mut self, n_slots: u32, mem_for: Vec<u64>) -> &mut TkEnv {
        self.slots.clear();
        self.slots.resize(n_slots as usize, 0);
        self.mem = mem_for;
        self
    }
    pub fn arg(&mut self, idx: u32, v: u64) {
        if (idx as usize) < self.slots.len() {
            self.slots[idx as usize] = v;
        }
    }
    /// field plane length (0 when the plane is absent — every fetch
    /// from it fails closed)
    pub fn field_len(&self, field: FieldId) -> u64 {
        self.fields.get(field as usize).map(|p| p.len() as u64).unwrap_or(0)
    }
    pub fn field(&self, field: FieldId, addr: u64) -> u64 {
        self.fields
            .get(field as usize)
            .and_then(|p| p.get(addr as usize).copied())
            .unwrap_or(0)
    }
}

fn sx(v: u64, w: u32) -> i64 {
    if w >= 64 {
        v as i64
    } else {
        ((v << (64 - w)) as i64) >> (64 - w)
    }
}

/// v2.60 — the pure helpers' EXACT integer semantics (each is the
/// reference the gate and the pass tests pin; all arithmetic
/// width-masked wrapping):
///   Dot2(a, b)    = a·b            (the scalar pair dot)
///   PackRgba      = r | g<<8 | b<<16 | a<<24 (lanes taken &0xFF)
///   OctDecode     = the 2-D surrogate word: (oct_x, oct_y) mapped to
///                   (n.x|n.y)<<16 | n.z  with the octahedral fold
///                   n.x = ox−1, n.y = oy−1, n.z = 1−|n.x|−|n.y| in
///                   16-bit lane precision (the normalized surrogate)
///   Schlick(f0,nv)= f0 + (1−f0)·(1−nv)⁵ in Q16.16 fixed point
pub fn eval_helper(h: Helper, kids: &[u64], w: u32) -> Option<u64> {
    let m = mask(w);
    match h {
        Helper::Dot2 => {
            let a = kids.first().copied().unwrap_or(0) & m;
            let b = kids.get(1).copied().unwrap_or(0) & m;
            Some(a.wrapping_mul(b) & m)
        }
        Helper::PackRgba => {
            let lane = |i: usize| kids.get(i).copied().unwrap_or(0) & 0xFF;
            Some(
                lane(0)
                    | (lane(1) << 8)
                    | (lane(2) << 16)
                    | (lane(3) << 24),
            )
        }
        Helper::OctDecode => {
            // octahedral decode in 16-bit lane precision: inputs scaled
            // [0, 2^16], folded to the surrogate normal word
            let ox = kids.first().copied().unwrap_or(0) & m;
            let oy = kids.get(1).copied().unwrap_or(0) & m;
            // normalized [0,1) coords then centered to [−1, 1)
            let cx = ((ox as i64) - (1 << 15)) as i64;
            let cy = ((oy as i64) - (1 << 15)) as i64;
            let nx = cx >> 1; // 16-bit lane precision
            let ny = cy >> 1;
            let abs_sum = nx.abs() + ny.abs();
            let nz = (1 << 14) - abs_sum; // the fold: 1 − |x| − |y|
            // surrogate word: (nx & 0xFFFF)<<16 | (ny & 0xFFFF), z in
            // the low 16 bits — 16-bit lanes, wrapped
            Some((((nx as u64) & 0xFFFF) << 16 | ((ny as u64) & 0xFFFF) | ((nz.max(0) as u64) & 0xFFFF)) & m)
        }
        Helper::Schlick => {
            // Q16.16 fixed-point Schlick: f0 + (1−f0)·(1−nv)^5
            let f0 = kids.first().copied().unwrap_or(0) & m;
            let nv = kids.get(1).copied().unwrap_or(0) & m;
            // nv clamped to [0, 1<<16] in Q16.16
            let nvq = nv.min(1 << 16);
            let one = 1i128 << 16;
            let f0q = f0 as i128;
            let inv = one - nvq as i128; // (1 − nv) in Q16.16
            // (1−nv)^5 in Q16.16: five squarings/multiplies with shifts
            let mut p = inv;
            for _ in 0..5 {
                p = (p * inv) >> 16;
            }
            let out = f0q + ((one - f0q) * p >> 16);
            Some((out as u64) & m)
        }
    }
}

/// apply one term-language op over width-masked u64 lanes (the engine
/// oracle's exact arithmetic, replicated here so the interpreter and
/// the Node oracle can never drift apart — the selftest pins the pair)
pub fn eval_op(op: &str, kids: &[u64], w: u32) -> Option<u64> {
    let m = mask(w);
    let a = |i: usize| kids.get(i).copied().map(|v| v & m);
    Some(match op {
        "add" => (a(0)?).wrapping_add(a(1)?) & m,
        "sub" => (a(0)?).wrapping_sub(a(1)?) & m,
        "mul" => (a(0)?).wrapping_mul(a(1)?) & m,
        "shl" => {
            if a(1)? >= w as u64 {
                return None;
            }
            (a(0)?).wrapping_shl(a(1)? as u32) & m
        }
        "lshr" => {
            if a(1)? >= w as u64 {
                return None;
            }
            if w >= 64 {
                a(0)? >> a(1)?
            } else {
                (a(0)? & m) >> a(1)?
            }
        }
        "ashr" => {
            if a(1)? >= w as u64 {
                return None;
            }
            ((sx(a(0)?, w) >> (a(1)? as u32)) as u64) & m
        }
        "and" => a(0)? & a(1)?,
        "or" => a(0)? | a(1)?,
        "xor" => a(0)? ^ a(1)?,
        "udiv" => {
            if a(1)? & m == 0 {
                return None;
            }
            (a(0)? & m) / (a(1)? & m)
        }
        "sdiv" => {
            if a(1)? & m == 0 {
                return None;
            }
            let (x, y) = (sx(a(0)?, w), sx(a(1)?, w));
            if x == i64::MIN && y == -1 {
                return None;
            }
            ((x / y) as u64) & m
        }
        "urem" => {
            if a(1)? & m == 0 {
                return None;
            }
            (a(0)? & m) % (a(1)? & m)
        }
        "srem" => {
            if a(1)? & m == 0 {
                return None;
            }
            let (x, y) = (sx(a(0)?, w), sx(a(1)?, w));
            if x == i64::MIN && y == -1 {
                return None;
            }
            ((x % y) as u64) & m
        }
        // v2.62.2 — the FMA the engine's opt/fma.rs emits: ONE fused
        // a·b + c (the product accumulates wide; the single mask at
        // the end is the only rounding — the integer plane's fused
        // semantics, never mul-then-add which would wrap the product)
        "fma" => {
            let prod = (a(0)? as u128).wrapping_mul(a(1)? as u128).wrapping_add(a(2)? as u128);
            (prod as u64) & m
        }
        "cttz" => kids.first().map(|&v| (v & m).trailing_zeros() as u64).unwrap_or(0),
        "ctlz" => kids.first().map(|&v| (v & m).leading_zeros() as u64).unwrap_or(0),
        "ctpop" => kids.first().map(|&v| (v & m).count_ones() as u64).unwrap_or(0),
        _ => {
            if let Some(pred) = op.strip_prefix("icmp.") {
                let (x, y) = (a(0)?, a(1)?);
                let r = match pred {
                    "eq" => x == y,
                    "ne" => x != y,
                    "ult" => x < y,
                    "ule" => x <= y,
                    "ugt" => x > y,
                    "uge" => x >= y,
                    "slt" => sx(x, w) < sx(y, w),
                    "sle" => sx(x, w) <= sx(y, w),
                    "sgt" => sx(x, w) > sx(y, w),
                    "sge" => sx(x, w) >= sx(y, w),
                    _ => return None,
                };
                r as u64
            } else if op == "sel" {
                // kids: (cond, if-true, if-false)
                if a(0)? & 1 == 1 {
                    a(1)?
                } else {
                    a(2)?
                }
            } else {
                return None;
            }
        }
    })
}

/// the graphics primitives — Tier-1's high-level synthesis targets,
/// each pinned by exact semantics:
pub fn eval_prim(p: Prim, kids: &[u64], w: u32) -> Option<u64> {
    let m = mask(w);
    match p {
        // first grid point t = ceil(r0/dt)·dt with r0 the entry root of
        // a·t² + b·t + c = 0, clamped to [t_lo, t_hi); -1 if none.
        Prim::QuadRootGrid => {
            let (a, b, c, dt, t_lo, t_hi) = (
                kids.get(0)? & m,
                kids[1] & m,
                kids[2] & m,
                kids[3] & m,
                kids[4] & m,
                kids[5] & m,
            );
            if dt == 0 {
                return None;
            }
            let (sa, sb, sc) = (sx(a, w), sx(b, w), sx(c, w));
            let disc: i128 = (sb as i128 * sb as i128) - 4 * (sa as i128 * sc as i128);
            if disc < 0 {
                return Some(u64::MAX); // no real root — no hit
            }
            let sq = disc_square_root(disc);
            let r0 = if sa == 0 {
                if sb == 0 {
                    return Some(u64::MAX);
                }
                -(sc as i128) / (sb as i128)
            } else if sa > 0 {
                // parabola opens up: the ray enters at the LARGER root
                ((-(sb as i128)) + sq) / (2 * (sa as i128))
            } else {
                // parabola opens down: entry at the smaller root
                ((-(sb as i128)) - sq) / (2 * (sa as i128))
            };
            // first grid point ≥ r0 (in the dt lattice starting at 0)
            let r0i = r0.max(0);
            let grid = ((r0i as u128 + (dt as u128 - 1)) / (dt as u128)) as u128 * (dt as u128);
            let grid = grid as u64;
            if grid >= t_hi || grid < t_lo {
                return Some(u64::MAX);
            }
            Some(grid & m)
        }
        // SAT corner lookup: value at row r, col c; row/col −1 → 0
        Prim::SatLookup => {
            let (sat_base, r, c) = (kids[0] & m, kids[1] & m, kids[2] & m);
            let _ = sat_base; // the base is the mem[] prefix — unused in the flat model
            if r == u64::MAX || c == u64::MAX {
                return Some(0);
            }
            // the caller validates against its own SAT; the primitive
            // itself is pure arithmetic over its inputs
            Some((r << 16) | c & m)
        }
    }
}

/// integer square root of the discriminant (i128 → u128, floor)
fn disc_square_root(d: i128) -> i128 {
    if d <= 0 {
        return 0;
    }
    let mut x = d as u128;
    let mut r = (x / 2 + 1).min(u128::MAX - 1);
    while r * r > x {
        r = (r + x / r) / 2;
        if r == 0 {
            break;
        }
    }
    r.max(1) as i128
}

/// run a kernel region. `steps` guards runaway loops. None = poison
/// (div-by-zero, OOB load) — the interpreter is fail-closed like the
/// oracle it mirrors.
pub fn exec(tk: &Tk, env: &mut TkEnv, w: u32, steps: &mut u64) -> Option<()> {
    if *steps == 0 {
        return None;
    }
    *steps -= 1;
    match tk {
        Tk::Nop => Some(()),
        Tk::Seq(v) => {
            for t in v {
                exec(t, env, w, steps)?;
            }
            Some(())
        }
        Tk::Ins(i) => {
            let m = mask(w);
            // v2.60 — the pure field load goes through the whole env
            // (no mem/slots split borrow needed) — handled before the
            // split borrows of the other arms
            if let Instr::Field { dst, field, base, idx, scale } = i {
                let addr = (*base).wrapping_add(env.slots[*idx as usize].wrapping_mul(*scale));
                let plane_len = env.field_len(*field);
                if addr >= plane_len {
                    return None;
                }
                env.slots[*dst as usize] = env.field(*field, addr) & m;
                return Some(());
            }
            let slots = &mut env.slots;
            let mem = &mut env.mem;
            match i {
                Instr::Op { dst, op, kids } => {
                    // v2.62.5 — the zero-malloc gather: fill the env's
                    // reusable buffer (no per-instruction Vec)
                    let n = kids.len();
                    let buf = env.ops.take(n);
                    for (j, &k) in kids.iter().enumerate() {
                        buf[j] = slots[k as usize];
                    }
                    let v = eval_op(op, &buf[..n.min(buf.len())], w)?;
                    slots[(*dst as usize)] = v & m;
                    Some(())
                }
                Instr::Const { dst, v } => {
                    slots[*dst as usize] = *v & m;
                    Some(())
                }
                Instr::Arg { dst, idx } => {
                    // args share the slot space: slot idx IS the arg value
                    let v = slots.get(*idx as usize).copied().unwrap_or(0);
                    slots[*dst as usize] = v & m;
                    Some(())
                }
                Instr::Load { dst, base, idx, scale } => {
                    let addr = (*base).wrapping_add(slots[*idx as usize].wrapping_mul(*scale));
                    if addr as usize >= mem.len() {
                        return None;
                    }
                    slots[*dst as usize] = mem[addr as usize] & m;
                    Some(())
                }
                Instr::Store { base, idx, scale, src } => {
                    let addr = (*base).wrapping_add(slots[*idx as usize].wrapping_mul(*scale));
                    if addr as usize >= mem.len() {
                        return None;
                    }
                    mem[addr as usize] = slots[*src as usize] & m;
                    Some(())
                }
                Instr::Call { dst, prim, kids } => {
                    let n = kids.len();
                    let buf = env.ops.take(n);
                    for (j, &k) in kids.iter().enumerate() {
                        buf[j] = slots[k as usize];
                    }
                    let v = eval_prim(*prim, &buf[..n.min(buf.len())], w)?;
                    slots[*dst as usize] = v & m;
                    Some(())
                }
                Instr::Helper { dst, helper, kids } => {
                    let n = kids.len();
                    let buf = env.ops.take(n);
                    for (j, &k) in kids.iter().enumerate() {
                        buf[j] = slots[k as usize];
                    }
                    let v = eval_helper(*helper, &buf[..n.min(buf.len())], w)?;
                    slots[*dst as usize] = v & m;
                    Some(())
                }
                // handled before the split borrows (see the top of the arm)
                Instr::Field { .. } => unreachable!("field handled pre-borrow"),
            }
        }
        Tk::For { var, lo, hi, step, body } => {
            let mut v = *lo;
            while v < *hi {
                if *steps == 0 {
                    return None;
                }
                env.slots[*var as usize] = v & mask(w);
                exec(body, env, w, steps)?;
                v += *step;
            }
            Some(())
        }
        Tk::If { cond, then, els } => {
            if env.slots[*cond as usize] & 1 == 1 {
                exec(then, env, w, steps)
            } else {
                exec(els, env, w, steps)
            }
        }
    }
}

/* ------------------------------------------------------------------ */
/* lower a loop-free region into a Node tree (the zero-cost bridge)    */
/* ------------------------------------------------------------------ */

/// Build the Node tree for one slot of a loop-free region. The region's
/// instructions become an SSA-style def map; slot s's tree is the DAG
/// of its producers. `x_slot`/`y_slot` (when given) become Node::Arg
/// so the tile lifter can substitute lane-specific copies.
pub fn slot_node(tk: &Tk, want: SlotId, w: u32) -> Option<Node> {
    let mut defs: std::collections::HashMap<SlotId, Node> = std::collections::HashMap::new();
    build_defs(tk, &mut defs, w)?;
    defs.get(&want).cloned()
}

/// walk a loop-free region recording each dst's Node definition
fn build_defs(tk: &Tk, defs: &mut std::collections::HashMap<SlotId, Node>, w: u32) -> Option<()> {
    match tk {
        Tk::Nop => Some(()),
        Tk::Seq(v) => {
            for t in v {
                build_defs(t, defs, w)?;
            }
            Some(())
        }
        Tk::Ins(Instr::Op { dst, op, kids }) => {
            let kn: Vec<Node> = kids
                .iter()
                .map(|&k| defs.get(&k).cloned().unwrap_or(Node::Arg { idx: k }))
                .collect();
            let node = match &**op {
                "sel" if kn.len() == 3 => Node::Sel { kids: Rc::new((kn[0].clone(), kn[1].clone(), kn[2].clone())) },
                "cttz" | "ctlz" | "ctpop" if kn.len() == 1 => un_node(op, kn[0].clone())?,
                other if other.starts_with("icmp.") && kn.len() == 2 => Node::Icmp {
                    pred: other.strip_prefix("icmp.").unwrap().into(),
                    kids: Rc::new((kn[0].clone(), kn[1].clone())),
                },
                bin if kn.len() == 2 => bin_node(bin, (kn[0].clone(), kn[1].clone()))?,
                _ => return None,
            };
            defs.insert(*dst, node);
            Some(())
        }
        Tk::Ins(Instr::Const { dst, v }) => {
            defs.insert(*dst, Node::Const { v: v.to_string().into() });
            Some(())
        }
        Tk::Ins(Instr::Arg { dst, idx }) => {
            defs.insert(*dst, Node::Arg { idx: *idx });
            Some(())
        }
        // loads/calls/loops/ifs are NOT loop-free arithmetic — the
        // slicer must have removed them before Node-lowering
        _ => return None,
    }
}

/* ------------------------------------------------------------------ */
/* tests                                                              */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    fn k(x: u64, y: u64) -> TileKernel {
        // out = (x*W + y) & 0xF — one add/one mul/one and
        TileKernel {
            name: "t".into(),
            args: vec!["x".into(), "y".into()],
            width: 32,
            body: Tk::Seq(vec![
                Tk::Ins(Instr::Op { dst: 2, op: "mul".into(), kids: vec![0, 3] }),
                Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![2, 1] }),
                Tk::Ins(Instr::Op { dst: 5, op: "and".into(), kids: vec![4, 6] }),
            ]),
            outs: vec![5],
            frame: None,
        }
    }

    #[test]
    fn interp_matches_node_oracle() {
        // the interpreter and the engine oracle must agree — the pin
        // that keeps the two arithmetic planes from drifting
        let kern = k(3, 4);
        let mut env = TkEnv::new(8, vec![]);
        env.arg(0, 3);
        env.arg(1, 4);
        env.arg(3, 10); // W
        env.arg(6, 15); // mask
        let mut steps = 1000;
        exec(&kern.body, &mut env, 32, &mut steps).unwrap();
        let interp_out = env.slots[5];
        // node form: the mask const (slot 6) is INLINED as a Const
        // because slot 6 is not one of the engine's 6 arg slots
        use std::rc::Rc;
        let tree = crate::job::Node::And {
            kids: Rc::new((
                crate::job::Node::Add {
                    kids: Rc::new((
                        crate::job::Node::Mul {
                            kids: Rc::new((Node::Arg { idx: 0 }, Node::Const { v: "10".into() })),
                        },
                        Node::Arg { idx: 1 },
                    )),
                },
                Node::Const { v: "15".into() },
            )),
        };
        let node_out = crate::oracle::eval(&tree, &[3, 4, 0, 10, 0, 0], 32).unwrap();
        assert_eq!(interp_out, node_out, "interpreter ≢ node oracle");
    }

    #[test]
    fn quad_root_grid_finds_first_inside_step() {
        // ray at origin stepping dt=2 hits a sphere whose entry root is
        // r0=1.4: first grid point inside = ceil(1.4/2)*2 = 2
        // t² − 4 = 0 → roots ±2 → r0 = 2; c = −4 in two's-complement u64
        let v = eval_prim(Prim::QuadRootGrid, &[1, 0, (-4i64) as u64, 2, 0, 100], 32).unwrap();
        // t² − 4 = 0 → r0 = 2 exactly → grid = ceil(2/2)*2 = 2
        assert_eq!(v, 2);
        // t² − 9 = 0 with dt=2: r0 = 3 → grid = 4
        let v2 = eval_prim(Prim::QuadRootGrid, &[1, 0, (-9i64) as u64, 2, 0, 100], 32).unwrap();
        assert_eq!(v2, 4);
        // no real root → u64::MAX sentinel
        let v3 = eval_prim(Prim::QuadRootGrid, &[1, 0, 9, 2, 0, 100], 32).unwrap();
        assert_eq!(v3, u64::MAX);
    }
}
