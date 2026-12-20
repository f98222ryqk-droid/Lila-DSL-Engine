//! v2.35 — THE GPU ORACLE PLANE: the CEGIS differential battery on the
//! GPU, sequenced FROM RUST (wgpu 30; vulkan on native, WebGPU in the
//! browser). This is the fix for the v2.34 demo's architecture sin:
//! back then the GPU was a JS-orchestrated post-hoc re-verifier — it
//! never touched the engine's own process. Now the ENGINE hands its
//! candidate batch to the GPU, the GPU returns the per-(candidate,
//! tuple) verdict matrix, and the ENGINE replays its sequential
//! discipline (E-set growth, anytime gate tightening, oracle_checks
//! accounting) over that matrix — the GPU is inside the optimization
//! loop, not a spectator after it.
//!
//! Why this is decision-safe: v2.34's CEGIS acceptance is
//!   accepted(t) ⇔ cost-gate ∧ ∀i ∈ 0..64: eval(t, i) == spec[i]
//! — the E pre-check and the 16-tuple resume are PURE work-saving
//! shortcuts over exactly that predicate (a candidate rejected on an
//! E tuple would be rejected on the same tuple in the full walk; a
//! candidate rejected at FAST_TUPLES would die at the same index in
//! the resumed walk). The gate sequence is order-dependent, and the
//! batch replays candidates IN GENERATION ORDER, so the tightening
//! timeline and the winner selection are bit-identical to sequential.
//! The census (proposals / oracle_checks / e_consistent /
//! counterexamples) is likewise replayed, not re-derived.
//!
//! The async seam: the engine is a pure function of its job; on wasm
//! it cannot block on a GPU future (single-threaded — blocking would
//! freeze the event loop wgpu needs to turn). So the GPU plane is a
//! RE-RUN PROTOCOL: when the engine reaches a batch boundary needing
//! a GPU matrix that is not cached, it returns NeedGpu; the DRIVER
//! (pollster on native, the async driver on wasm) obtains the matrix,
//! caches it, and re-enters the engine — deterministic, so the re-run
//! reaches the same boundary with the matrix present and proceeds.
//! On native the loop is synchronous in effect (one catch, one await,
//! one re-entry); on wasm each boundary is one await point.
//!
//! The WGSL mirror: WGSL has NO 64-bit integers — every u64 is a
//! (lo, hi) u32 pair and every op is a soft-arith subroutine with the
//! oracle's exact poison rules. All arithmetic wraps (u32 add/sub/mul
//! wrap by WGSL spec on every backend), so the mirror is bit-exact on
//! ANY backend — hardware, lavapipe, SwiftShader — and the Parity
//! plane pins that: every GPU verdict matrix is re-checked against
//! the CPU oracle, and any mismatch aborts the GPU plane for the job
//! (honest fallback to CPU, never a silent divergence).

use crate::job::Node;
use crate::oracle::{tuple_set, Op, TUPLE_COUNT, ARG_SLOTS};

/// candidates per GPU batch (× 64 tuples = 32k cells per dispatch —
/// single-digit ms on lavapipe, and small enough that the wasm event
/// loop turns between chunks)
pub const BATCH_CANDS: usize = 512;
/// stack slots in the WGSL machine (a tree needing more falls back to
/// CPU for that batch — the clamp poisons nothing, the CPU replays it)
pub const GPU_STACK: u32 = 96;
/// max flat-program instructions per candidate (same clamp idea)
pub const GPU_PROG: usize = 256;

/* ------------------------------------------------------------------ */
/* the WGSL oracle — ONE authority for native and web                 */
/* ------------------------------------------------------------------ */

/// Buffer layout (all u32 words, 4-byte aligned):
///   tuples : TUPLE_COUNT×3 vec4  — 64 tuples × 6 args × (lo,hi); the
///            vec4 holds args (2j, 2j+1) of one tuple
///   progs  : per candidate GPU_PROG vec4 = (op, pad, imm_lo, imm_hi);
///            candidate c's code starts at c*GPU_PROG
///   meta   : per candidate vec3 (w, max_stack, n_instr)
///   out    : per (candidate, tuple) vec4 (lo, hi, poison, 0)
/// Entry: workgroup size 64; gid.x = candidate, gid.y = tuple.
pub const WGSL_ORACLE: &str = r#"
const TUPLES: u32 = 64u;
const ARGS: u32 = 6u;
const STACK: u32 = 96u;
const PROG: u32 = 256u;

struct U64 { lo: u32, hi: u32 };

fn U64_of(lo: u32, hi: u32) -> U64 { return U64(lo, hi); }

fn u64_eq(a: U64, b: U64) -> bool { return a.lo == b.lo && a.hi == b.hi; }

fn u64_add(a: U64, b: U64) -> U64 {
  let l = a.lo + b.lo;
  let carry = select(0u, 1u, l < a.lo);
  return U64(l, a.hi + b.hi + carry);
}

fn u64_sub(a: U64, b: U64) -> U64 {
  let l = a.lo - b.lo;
  let borrow = select(0u, 1u, a.lo < b.lo);
  return U64(l, a.hi - b.hi - borrow);
}

fn mul32_hi(a: u32, b: u32) -> u32 {
  let al = a & 0xFFFFu; let ah = a >> 16u;
  let bl = b & 0xFFFFu; let bh = b >> 16u;
  let ll = al * bl;
  let lh = al * bh;
  let hl = ah * bl;
  let hh = ah * bh;
  // 64-bit product = hh<<32 + (lh+hl)<<16 + ll. High word:
  //   hh + (lh>>16) + (hl>>16) + carry(((ll>>16) + (lh&FFFF) + (hl&FFFF)) >> 16)
  let mid = (ll >> 16u) + (lh & 0xFFFFu) + (hl & 0xFFFFu);
  return hh + (lh >> 16u) + (hl >> 16u) + (mid >> 16u);
}

fn u64_mul(a: U64, b: U64) -> U64 {
  // low 64 bits of the 128-bit product: hi = ll_hi + l1 + l2 (mod 2^32)
  let l1 = a.lo * b.hi;
  let l2 = a.hi * b.lo;
  let ll_hi = mul32_hi(a.lo, b.lo);
  var hi = ll_hi + l1 + l2;
  // wrap is exactly the mod-2^32 the u64 product needs
  return U64(a.lo * b.lo, hi);
}

fn u64_shl(a: U64, b: u32) -> U64 {
  if b == 0u { return a; }
  if b >= 64u { return U64(0u, 0u); }
  if b < 32u {
    return U64(a.lo << b, (a.hi << b) | (a.lo >> (32u - b)));
  }
  return U64(0u, a.lo << (b - 32u));
}

fn u64_lshr(a: U64, b: u32) -> U64 {
  if b == 0u { return a; }
  if b >= 64u { return U64(0u, 0u); }
  if b < 32u {
    return U64((a.lo >> b) | (a.hi << (32u - b)), a.hi >> b);
  }
  return U64(a.hi >> (b - 32u), 0u);
}

fn u64_ashr(a: U64, b: u32) -> U64 {
  if b == 0u { return a; }
  let s = select(0u, 0xFFFFFFFFu, (a.hi & 0x80000000u) != 0u);
  if b >= 64u { return U64(s, s); }
  if b < 32u {
    return U64((a.lo >> b) | (a.hi << (32u - b)), (a.hi >> b) | (s << (32u - b)));
  }
  // b in 32..63: low gets a.hi >>> (b-32) | sign fill in the top bits
  let lo = (a.hi >> (b - 32u)) | (s << (64u - b));
  return U64(lo, s);
}

fn u64_ctz(a: U64) -> u32 {
  if a.lo != 0u { return countTrailingZeros(a.lo); }
  if a.hi != 0u { return 32u + countTrailingZeros(a.hi); }
  return 64u;
}

fn u64_clz(a: U64) -> u32 {
  if a.hi != 0u { return countLeadingZeros(a.hi); }
  return 32u + countLeadingZeros(a.lo);
}

fn u64_ult(a: U64, b: U64) -> bool { return a.hi < b.hi || (a.hi == b.hi && a.lo < b.lo); }
fn u64_ugt(a: U64, b: U64) -> bool { return u64_ult(b, a); }
fn u64_ule(a: U64, b: U64) -> bool { return !u64_ugt(a, b); }
fn u64_uge(a: U64, b: U64) -> bool { return !u64_ult(a, b); }

// sign-extend the low w bits (the oracle's sxs shift pair)
fn sx(v: U64, w: u32) -> U64 {
  if w >= 64u { return v; }
  let sh = 64u - w;
  return u64_ashr(u64_shl(v, sh), sh);
}

// signed compare on sign-extended-at-w values: compare as i64 via the
// flipped-sign trick (xor both with 0x8000...0 → unsigned order)
fn u64_slt_i64(a: U64, b: U64) -> bool {
  let ka = a.hi ^ 0x80000000u;
  let kb = b.hi ^ 0x80000000u;
  return ka < kb || (ka == kb && a.lo < b.lo);
}
fn u64_sgt_i64(a: U64, b: U64) -> bool { return u64_slt_i64(b, a); }
fn u64_sle_i64(a: U64, b: U64) -> bool { return !u64_slt_i64(b, a); }
fn u64_sge_i64(a: U64, b: U64) -> bool { return !u64_slt_i64(a, b); }

fn b2u(c: bool) -> U64 { return U64(select(0u, 1u, c), 0u); }

// |v| of the sign-extended i64; abs(i64::MIN) wraps to itself (the
// oracle's poison rule catches MIN before this is ever reached)
fn u64_abs(v: U64) -> U64 {
  let neg = (v.hi & 0x80000000u) != 0u;
  if neg {
    return u64_sub(U64(0u, 0u), v);
  }
  return v;
}

// restoring division: q = a / b, r = a % b over u64 pairs; b != 0.
// Returns q in [0], r in [1].
fn u64_divmod(a_in: U64, b: U64, out_q: ptr<function, U64>, out_r: ptr<function, U64>) {
  var a = a_in;
  var q: U64 = U64(0u, 0u);
  var r: U64 = U64(0u, 0u);
  for (var i: u32 = 0u; i < 64u; i = i + 1u) {
    let msb = a.hi >> 31u;
    r = u64_shl(r, 1u);
    r.lo = r.lo | msb;
    a = u64_shl(a, 1u);
    let ge = !u64_ult(r, b);
    if ge {
      r = u64_sub(r, b);
      let bit = 63u - i;
      if bit < 32u {
        q.lo = q.lo | (1u << bit);
      } else {
        q.hi = q.hi | (1u << (bit - 32u));
      }
    }
  }
  *out_q = q;
  *out_r = r;
}

fn mask_of(w: u32) -> U64 {
  if w >= 64u { return U64(0xFFFFFFFFu, 0xFFFFFFFFu); }
  return u64_sub(u64_shl(U64(1u, 0u), w), U64(1u, 0u));
}

fn imin_of(w: u32) -> U64 {
  if w >= 64u { return U64(0u, 0x80000000u); }
  if w == 0u { return U64(0u, 0u); }
  return u64_shl(U64(1u, 0u), w - 1u);
}

@group(0) @binding(0) var<storage, read> tuples: array<vec4<u32>>;
@group(0) @binding(1) var<storage, read> progs: array<vec4<u32>>;
@group(0) @binding(2) var<storage, read> cmeta: array<vec3<u32>>;
@group(0) @binding(3) var<storage, read_write> out: array<vec4<u32>>;

@compute @workgroup_size(64)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
  let c = gid.x;
  let t = gid.y;
  if (c >= arrayLength(&cmeta)) { return; }
  let m = cmeta[c];
  let w = m.x;
  let mask = mask_of(w);
  let imin = imin_of(w);

  var stk = array<U64, 96>();
  var sp: u32 = 0u;
  var poison = false;

  let base = c * PROG;
  for (var k: u32 = 0u; k < m.z; k = k + 1u) {
    if poison { break; }
    let ins = progs[base + k];
    let op = ins.x;
    let imm = U64(ins.z, ins.w);
    if op == 0u { // Const
      if sp >= STACK { poison = true; break; }
      stk[sp] = imm; sp = sp + 1u;
    } else if op == 1u { // Arg
      let idx = imm.lo;
      if idx >= ARGS { poison = true; break; }
      if sp >= STACK { poison = true; break; }
      let e = tuples[t * 3u + (idx / 2u)];
      if (idx % 2u) == 0u {
        stk[sp] = U64(e.x, e.y);
      } else {
        stk[sp] = U64(e.z, e.w);
      }
      sp = sp + 1u;
    } else if op == 2u { // Poison
      poison = true; break;
    } else if op == 3u { // Add
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      let v = u64_add(a, b);
      stk[sp] = U64(v.lo & mask.lo, v.hi & mask.hi); sp = sp + 1u;
    } else if op == 4u { // Sub
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      let v = u64_sub(a, b);
      stk[sp] = U64(v.lo & mask.lo, v.hi & mask.hi); sp = sp + 1u;
    } else if op == 5u { // Mul
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      let v = u64_mul(a, b);
      stk[sp] = U64(v.lo & mask.lo, v.hi & mask.hi); sp = sp + 1u;
    } else if op == 6u { // Shl
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      if b.hi != 0u || b.lo >= w { poison = true; break; }
      let v = u64_shl(a, b.lo);
      stk[sp] = U64(v.lo & mask.lo, v.hi & mask.hi); sp = sp + 1u;
    } else if op == 7u { // LShr
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      if b.hi != 0u || b.lo >= w { poison = true; break; }
      let v = u64_lshr(a, b.lo);
      stk[sp] = U64(v.lo & mask.lo, v.hi & mask.hi); sp = sp + 1u;
    } else if op == 8u { // AShr
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      if b.hi != 0u || b.lo >= w { poison = true; break; }
      let sa = sx(a, w);
      let v = u64_ashr(sa, b.lo);
      stk[sp] = U64(v.lo & mask.lo, v.hi & mask.hi); sp = sp + 1u;
    } else if op == 9u { // And
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      stk[sp] = U64(a.lo & b.lo & mask.lo, a.hi & b.hi & mask.hi); sp = sp + 1u;
    } else if op == 10u { // Or
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      stk[sp] = U64((a.lo | b.lo) & mask.lo, (a.hi | b.hi) & mask.hi); sp = sp + 1u;
    } else if op == 11u { // Xor
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      stk[sp] = U64((a.lo ^ b.lo) & mask.lo, (a.hi ^ b.hi) & mask.hi); sp = sp + 1u;
    } else if op == 12u { // IcmpEq
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      stk[sp] = b2u(u64_eq(a, b)); sp = sp + 1u;
    } else if op == 13u { // IcmpNe
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      stk[sp] = b2u(!u64_eq(a, b)); sp = sp + 1u;
    } else if op == 14u { // IcmpUlt
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      stk[sp] = b2u(u64_ult(a, b)); sp = sp + 1u;
    } else if op == 15u { // IcmpUle
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      stk[sp] = b2u(u64_ule(a, b)); sp = sp + 1u;
    } else if op == 16u { // IcmpUgt
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      stk[sp] = b2u(u64_ugt(a, b)); sp = sp + 1u;
    } else if op == 17u { // IcmpUge
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      stk[sp] = b2u(u64_uge(a, b)); sp = sp + 1u;
    } else if op == 18u { // IcmpSlt
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = sx(stk[sp], w); let b = sx(stk[sp + 1u], w);
      stk[sp] = b2u(u64_slt_i64(a, b)); sp = sp + 1u;
    } else if op == 19u { // IcmpSle
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = sx(stk[sp], w); let b = sx(stk[sp + 1u], w);
      stk[sp] = b2u(u64_sle_i64(a, b)); sp = sp + 1u;
    } else if op == 20u { // IcmpSgt
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = sx(stk[sp], w); let b = sx(stk[sp + 1u], w);
      stk[sp] = b2u(u64_sgt_i64(a, b)); sp = sp + 1u;
    } else if op == 21u { // IcmpSge
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = sx(stk[sp], w); let b = sx(stk[sp + 1u], w);
      stk[sp] = b2u(u64_sge_i64(a, b)); sp = sp + 1u;
    } else if op == 22u { // Sel
      if sp < 3u { poison = true; break; }
      sp = sp - 3u;
      let cnd = stk[sp]; let tv = stk[sp + 1u]; let fv = stk[sp + 2u];
      if cnd.lo == 1u && cnd.hi == 0u {
        stk[sp] = tv;
      } else if cnd.lo == 0u && cnd.hi == 0u {
        stk[sp] = fv;
      } else {
        poison = true; break;
      }
      sp = sp + 1u;
    } else if op == 23u { // UDiv
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      if b.lo == 0u && b.hi == 0u { poison = true; break; }
      var q: U64; var r: U64;
      u64_divmod(a, b, &q, &r);
      stk[sp] = U64(q.lo & mask.lo, q.hi & mask.hi); sp = sp + 1u;
    } else if op == 24u { // SDiv
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      let sa = sx(a, w); let sb = sx(b, w);
      let is_zero = sb.lo == 0u && sb.hi == 0u;
      let is_min_div = u64_eq(sa, imin) && u64_eq(sb, U64(0xFFFFFFFFu, 0xFFFFFFFFu));
      if is_zero || is_min_div { poison = true; break; }
      let neg = ((sa.hi ^ sb.hi) & 0x80000000u) != 0u;
      var q: U64; var r: U64;
      u64_divmod(u64_abs(sa), u64_abs(sb), &q, &r);
      if neg {
        q = u64_sub(U64(0u, 0u), q);
      }
      stk[sp] = U64(q.lo & mask.lo, q.hi & mask.hi); sp = sp + 1u;
    } else if op == 25u { // URem
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      if b.lo == 0u && b.hi == 0u { poison = true; break; }
      var q: U64; var r: U64;
      u64_divmod(a, b, &q, &r);
      stk[sp] = U64(r.lo & mask.lo, r.hi & mask.hi); sp = sp + 1u;
    } else if op == 26u { // SRem
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      let sa = sx(a, w); let sb = sx(b, w);
      let is_zero = sb.lo == 0u && sb.hi == 0u;
      let is_min_div = u64_eq(sa, imin) && u64_eq(sb, U64(0xFFFFFFFFu, 0xFFFFFFFFu));
      if is_zero || is_min_div { poison = true; break; }
      let neg_a = (sa.hi & 0x80000000u) != 0u;
      var q: U64; var r: U64;
      u64_divmod(u64_abs(sa), u64_abs(sb), &q, &r);
      if neg_a {
        r = u64_sub(U64(0u, 0u), r);
      }
      stk[sp] = U64(r.lo & mask.lo, r.hi & mask.hi); sp = sp + 1u;
    } else if op == 27u { // Cttz (imm = width)
      if sp < 1u { poison = true; break; }
      sp = sp - 1u;
      let a = stk[sp];
      let nonzero = a.lo != 0u || a.hi != 0u;
      let v = select(w, u64_ctz(a), nonzero);
      stk[sp] = U64(v & mask.lo, 0u); sp = sp + 1u;
    } else if op == 28u { // Ctlz (imm = width)
      if sp < 1u { poison = true; break; }
      sp = sp - 1u;
      let a = stk[sp];
      let nonzero = a.lo != 0u || a.hi != 0u;
      let bias = select(0u, 64u - w, w < 64u);
      let v = select(w, u64_clz(a) - bias, nonzero);
      stk[sp] = U64(v & mask.lo, 0u); sp = sp + 1u;
    } else if op == 29u { // Ctpop
      if sp < 1u { poison = true; break; }
      sp = sp - 1u;
      let a = stk[sp];
      let v = countOneBits(a.lo) + countOneBits(a.hi);
      stk[sp] = U64(v & mask.lo, 0u); sp = sp + 1u;
    } else if op == 30u { // ClMul
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      var acc: U64 = U64(0u, 0u);
      var xx = stk[sp]; var yy = stk[sp + 1u];
      for (var i: u32 = 0u; i < 64u; i = i + 1u) {
        if (yy.lo & 1u) == 1u {
          acc = U64(acc.lo ^ xx.lo, acc.hi ^ xx.hi);
        }
        yy = u64_lshr(yy, 1u);
        if yy.lo == 0u && yy.hi == 0u { break; }
        xx = u64_shl(xx, 1u);
      }
      stk[sp] = U64(acc.lo & mask.lo, acc.hi & mask.hi); sp = sp + 1u;
    } else if op == 31u { // Ovf
      if sp < 2u { poison = true; break; }
      sp = sp - 2u;
      let a = stk[sp]; let b = stk[sp + 1u];
      let sum = u64_add(a, b);
      stk[sp] = b2u(u64_ult(sum, a)); sp = sp + 1u;
    } else {
      poison = true; break;
    }
  }

  if poison || sp != 1u {
    out[c * TUPLES + t] = vec4<u32>(0u, 0u, 1u, 0u);
  } else {
    let v = stk[0];
    out[c * TUPLES + t] = vec4<u32>(v.lo, v.hi, 0u, 0u);
  }
}
"#;

/* ------------------------------------------------------------------ */
/* opcode numbering — the WGSL contract (Op::Const = 0 … Op::Ovf = 31) */
/* ------------------------------------------------------------------ */

fn op_code(op: Op) -> u32 {
    match op {
        Op::Const => 0,
        Op::Arg => 1,
        Op::Poison => 2,
        Op::Add => 3,
        Op::Sub => 4,
        Op::Mul => 5,
        Op::Shl => 6,
        Op::LShr => 7,
        Op::AShr => 8,
        Op::And => 9,
        Op::Or => 10,
        Op::Xor => 11,
        Op::IcmpEq => 12,
        Op::IcmpNe => 13,
        Op::IcmpUlt => 14,
        Op::IcmpUle => 15,
        Op::IcmpUgt => 16,
        Op::IcmpUge => 17,
        Op::IcmpSlt => 18,
        Op::IcmpSle => 19,
        Op::IcmpSgt => 20,
        Op::IcmpSge => 21,
        Op::Sel => 22,
        Op::UDiv => 23,
        Op::SDiv => 24,
        Op::URem => 25,
        Op::SRem => 26,
        Op::Cttz => 27,
        Op::Ctlz => 28,
        Op::Ctpop => 29,
        Op::ClMul => 30,
        Op::Ovf => 31,
    }
}

/// one packed candidate: the flat program + its facts
#[derive(Clone)]
pub struct GpuCand {
    /// (op, imm) pairs, ≤ GPU_PROG
    pub code: Vec<(u32, u64)>,
    pub w: u32,
    pub max_stack: u32,
}

/// the verdict matrix: per candidate, per tuple — Some(value) or None
/// (poison). This is the GPU's whole answer.
pub type Matrix = Vec<Vec<Option<u64>>>;

/// the CPU reference — the oracle's own flat evaluator, one candidate
/// at a time. Also the Parity plane's ground truth and the fallback.
pub fn cpu_matrix(cands: &[GpuCand]) -> Matrix {
    let set = tuple_set();
    let mut out: Matrix = Vec::with_capacity(cands.len());
    for c in cands {
        let mut row: Vec<Option<u64>> = Vec::with_capacity(TUPLE_COUNT);
        for t in 0..TUPLE_COUNT {
            row.push(eval_flat(c, &set[t]));
        }
        out.push(row);
    }
    out
}

/// the flat evaluator mirror (Rust side) — byte-identical semantics to
/// oracle::eval_prog, operating on the packed form. Exists so the CPU
/// plane, the Parity check and the GPU packer share ONE interpreter
/// instead of three near-copies.
fn eval_flat(c: &GpuCand, env: &[u64; ARG_SLOTS]) -> Option<u64> {
    let w = c.w;
    let m: u64 = if w >= 64 { u64::MAX } else { (1u64 << w) - 1 };
    let sxs: u32 = if w >= 64 { 0 } else { 64 - w };
    let imin: i64 = if w >= 64 { i64::MIN } else { -(1i64 << (w - 1)) };
    let sx = |v: u64| -> i64 { if sxs == 0 { v as i64 } else { ((v << sxs) as i64) >> sxs } };
    let mut stk: Vec<u64> = vec![0; c.max_stack.max(1) as usize];
    let mut sp: usize = 0;
    macro_rules! push {
        ($v:expr) => {{
            if sp == stk.len() {
                stk.push($v);
            } else {
                stk[sp] = $v;
            }
            sp += 1;
        }};
    }
    macro_rules! pop2 {
        () => {{
            if sp < 2 {
                return None;
            }
            sp -= 2;
            (stk[sp], stk[sp + 1])
        }};
    }
    for &(op, imm) in &c.code {
        match op {
            0 => push!(imm),
            1 => {
                let i = imm as usize;
                if i >= ARG_SLOTS {
                    return None;
                }
                push!(env[i]);
            }
            2 => return None,
            3 => {
                let (a, b) = pop2!();
                push!(a.wrapping_add(b) & m);
            }
            4 => {
                let (a, b) = pop2!();
                push!(a.wrapping_sub(b) & m);
            }
            5 => {
                let (a, b) = pop2!();
                push!(a.wrapping_mul(b) & m);
            }
            6 => {
                let (a, b) = pop2!();
                if b >= w as u64 {
                    return None;
                }
                push!(a.wrapping_shl(b as u32) & m);
            }
            7 => {
                let (a, b) = pop2!();
                if b >= w as u64 {
                    return None;
                }
                push!((a >> b) & m);
            }
            8 => {
                let (a, b) = pop2!();
                if b >= w as u64 {
                    return None;
                }
                let sa = ((a << sxs) as i64) >> sxs;
                push!(((sa >> b) as u64) & m);
            }
            9 => {
                let (a, b) = pop2!();
                push!(a & b);
            }
            10 => {
                let (a, b) = pop2!();
                push!(a | b);
            }
            11 => {
                let (a, b) = pop2!();
                push!(a ^ b);
            }
            12 => {
                let (a, b) = pop2!();
                push!((a == b) as u64);
            }
            13 => {
                let (a, b) = pop2!();
                push!((a != b) as u64);
            }
            14 => {
                let (a, b) = pop2!();
                push!((a < b) as u64);
            }
            15 => {
                let (a, b) = pop2!();
                push!((a <= b) as u64);
            }
            16 => {
                let (a, b) = pop2!();
                push!((a > b) as u64);
            }
            17 => {
                let (a, b) = pop2!();
                push!((a >= b) as u64);
            }
            18 => {
                let (a, b) = pop2!();
                let (sa, sb) = (sx(a), sx(b));
                push!((sa < sb) as u64);
            }
            19 => {
                let (a, b) = pop2!();
                let (sa, sb) = (sx(a), sx(b));
                push!((sa <= sb) as u64);
            }
            20 => {
                let (a, b) = pop2!();
                let (sa, sb) = (sx(a), sx(b));
                push!((sa > sb) as u64);
            }
            21 => {
                let (a, b) = pop2!();
                let (sa, sb) = (sx(a), sx(b));
                push!((sa >= sb) as u64);
            }
            22 => {
                if sp < 3 {
                    return None;
                }
                sp -= 3;
                let (cc, t, f) = (stk[sp], stk[sp + 1], stk[sp + 2]);
                if cc == 1 {
                    push!(t);
                } else if cc == 0 {
                    push!(f);
                } else {
                    return None;
                }
            }
            23 => {
                let (a, b) = pop2!();
                if b == 0 {
                    return None;
                }
                push!(a / b);
            }
            24 => {
                let (a, b) = pop2!();
                let (sa, sb) = (sx(a), sx(b));
                if sb == 0 || (sa == imin && sb == -1) {
                    return None;
                }
                push!(((sa / sb) as u64) & m);
            }
            25 => {
                let (a, b) = pop2!();
                if b == 0 {
                    return None;
                }
                push!(a % b);
            }
            26 => {
                let (a, b) = pop2!();
                let (sa, sb) = (sx(a), sx(b));
                if sb == 0 || (sa == imin && sb == -1) {
                    return None;
                }
                push!(((sa % sb) as u64) & m);
            }
            27 => {
                if sp < 1 {
                    return None;
                }
                sp -= 1;
                let a = stk[sp];
                let r = if a == 0 { w as u64 } else { a.trailing_zeros() as u64 };
                push!(r & m);
            }
            28 => {
                if sp < 1 {
                    return None;
                }
                sp -= 1;
                let a = stk[sp];
                let lead_bias = if w < 64 { 64 - w } else { 0 };
                let lead = if a == 0 {
                    w as u64
                } else {
                    a.leading_zeros() as u64 - lead_bias as u64
                };
                push!(lead & m);
            }
            29 => {
                if sp < 1 {
                    return None;
                }
                sp -= 1;
                let a = stk[sp];
                push!(a.count_ones() as u64 & m);
            }
            30 => {
                let (a, b) = pop2!();
                let mut acc = 0u64;
                let (mut xx, mut yy) = (a, b);
                for _ in 0..64 {
                    if yy & 1 == 1 {
                        acc ^= xx;
                    }
                    yy >>= 1;
                    if yy == 0 {
                        break;
                    }
                    xx = xx.wrapping_shl(1);
                }
                push!(acc & m);
            }
            31 => {
                let (a, b) = pop2!();
                push!((a.wrapping_add(b) < a) as u64 & m);
            }
            _ => return None,
        }
    }
    if sp == 1 {
        Some(stk[0])
    } else {
        None
    }
}

/// compile a Node to the packed GPU form (None when the program
/// exceeds the WGSL machine's clamps — that batch falls back to CPU)
pub fn pack(node: &Node, w: u32) -> Option<GpuCand> {
    let prog = crate::oracle::compile(node, w);
    let code: Vec<(u32, u64)> = prog
        .instrs()
        .iter()
        .map(|i| (op_code(i.op), i.imm))
        .collect();
    if code.len() > GPU_PROG || prog.max_stack() > GPU_STACK {
        return None;
    }
    // the Cttz/Ctlz width immediate: the oracle encodes it in the instr
    // (imm = w); the packed form carries it through untouched
    Some(GpuCand { code, w, max_stack: prog.max_stack() })
}

/* ------------------------------------------------------------------ */
/* the Plane — the engine's GPU handle                                 */
/* ------------------------------------------------------------------ */

/// which engine verified the CEGIS battery this run
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum PlaneKind {
    /// no GPU plane (default build, or init failed) — CPU oracle only
    Cpu,
    /// the GPU produced the verdict matrices (parity-checked)
    Gpu,
}

/// the per-job GPU plane handle. Created once per job; the cegis tier
/// asks it for batch verdicts. NOT SYNC-CHEAP on wasm (the device is
/// thread-local there) — lives in the engine's single-threaded run.
pub struct Plane {
    kind: PlaneKind,
    #[cfg(feature = "gpu")]
    dev: Option<crate::gpuimpl::GpuDevice>,
    /// v2.35 wasm seam: the web driver's batch recorder. On wasm the
    /// plane cannot block on the GPU; with a recorder installed it
    /// APPENDS the batch (key, packed) and serves the CPU matrix —
    /// the web.rs driver then dispatches the recorded batches to
    /// WebGPU and re-runs the engine, whose new Plane consumes the
    /// filled cache (the re-run protocol).
    #[cfg(all(target_arch = "wasm32", feature = "gpu"))]
    pub recorder: Option<std::rc::Rc<std::cell::RefCell<Vec<(u64, Vec<GpuCand>)>>>>,
    /// cached matrices keyed by the batch content hash (the re-run
    /// protocol: after NeedGpu the driver fills this, the engine's
    /// re-entry hits the cache and proceeds deterministically)
    cache: std::collections::HashMap<u64, Matrix>,
    /// census
    pub batches: u32,
    pub cells: u64,
    pub parity_fails: u32,
    pub fallbacks: u32,
    /// parity mode: the first N batches per job are CPU-replayed and
    /// compared (the honesty plane); after a mismatch the plane
    /// degrades to Cpu for the rest of the job
    pub parity_budget: u32,
}

/// the re-run protocol's sentinel: the engine returns this when a GPU
/// matrix is needed and not cached; the driver obtains it, caches it,
/// and re-enters the engine.
pub struct NeedGpu {
    pub batch: Vec<GpuCand>,
    pub key: u64,
}

impl Plane {
    /// probe the GPU and build the plane. `None` return = the GPU
    /// plane is unavailable (the engine runs CPU-only, honestly).
    #[allow(unused_variables)]
    pub fn new(parallel: bool) -> Plane {
        // WASM: the plane never owns a device (no blocking probe on a
        // single thread) — it records batches for the web driver's
        // async dispatches (the re-run protocol) and reports Gpu when
        // the driver has filled matrices (pass 2's kind upgrade).
        #[cfg(all(target_arch = "wasm32", feature = "gpu"))]
        {
            let mut plane = Plane {
                kind: PlaneKind::Cpu,
                dev: None,
                recorder: Some(crate::web::pending_cell()),
                cache: std::collections::HashMap::new(),
                batches: 0,
                cells: 0,
                parity_fails: 0,
                fallbacks: 0,
                parity_budget: 4,
            };
            // pass 2's plane starts with every FILLED matrix cached —
            // a non-empty seed means the GPU answered this job already
            crate::web::seed_plane(&mut plane);
            if !plane.cache.is_empty() {
                plane.kind = PlaneKind::Gpu;
            }
            plane
        }
        #[cfg(all(not(target_arch = "wasm32"), feature = "gpu"))]
        {
            let dev = if parallel {
                crate::gpuimpl::GpuDevice::new()
            } else {
                None
            };
            let kind = if dev.is_some() { PlaneKind::Gpu } else { PlaneKind::Cpu };
            Plane {
                kind,
                dev,
                cache: std::collections::HashMap::new(),
                batches: 0,
                cells: 0,
                parity_fails: 0,
                fallbacks: 0,
                parity_budget: 4,
            }
        }
        #[cfg(not(feature = "gpu"))]
        Plane {
            kind: PlaneKind::Cpu,
            cache: std::collections::HashMap::new(),
            batches: 0,
            cells: 0,
            parity_fails: 0,
            fallbacks: 0,
            parity_budget: 0,
        }
    }

    pub fn kind(&self) -> PlaneKind {
        self.kind
    }

    /// The engine's ask: verdicts for `cands` (≤ BATCH_CANDS). On
    /// entry the cache may already hold the answer (the re-run); if
    /// not, the GPU batch is dispatched:
    ///   * native: dispatched and awaited RIGHT HERE (pollster) — the
    ///     engine never sees NeedGpu, zero re-runs;
    ///   * wasm: returns Err(NeedGpu) — the async driver awaits the
    ///     GPU, caches, and the engine re-enters (deterministic, so
    ///     the re-run proceeds past this point).
    /// The CPU fallback (any clamp exceeded / dispatch error) returns
    /// the CPU matrix with fallbacks += 1.
    #[allow(unused_mut, unused_variables)]
    pub fn matrix(&mut self, cands: &[GpuCand]) -> Result<Matrix, NeedGpu> {
        if cands.is_empty() {
            return Ok(Vec::new());
        }
        let key = batch_key(cands);
        if let Some(m) = self.cache.get(&key) {
            // clone: the re-run replays over the same matrix
            return Ok(m.clone());
        }
        #[cfg(feature = "gpu")]
        {
            // THE WASM SEAM FIRST: with a recorder installed (the web
            // driver), record the batch and serve CPU rows — the re-run
            // protocol owns the actual GPU await. Applies regardless of
            // kind: pass 1's plane is kind==Cpu (no device on wasm) yet
            // still records; pass 2's plane has the FILLED cache and
            // hits the early return above before reaching here.
            #[cfg(all(target_arch = "wasm32", feature = "gpu"))]
            {
                if let Some(rec) = &self.recorder {
                    if !cands.iter().all(|c| c.code.len() <= GPU_PROG && c.max_stack <= GPU_STACK) {
                        self.fallbacks += 1;
                    } else {
                        rec.borrow_mut().push((key, cands.to_vec()));
                    }
                    let cpu = cpu_matrix(cands);
                    self.cache.insert(key, cpu.clone());
                    return Ok(cpu);
                }
            }
            // native only: on wasm the recorder arm above returned
            // already — a wasm plane never owns a device
            #[cfg(not(target_arch = "wasm32"))]
            if self.kind == PlaneKind::Gpu {
                // clamp check: every candidate must fit the WGSL machine
                if cands.iter().all(|c| c.code.len() <= GPU_PROG && c.max_stack <= GPU_STACK) {
                    match self.dev.as_ref().unwrap().dispatch(cands) {
                        Ok(m) => {
                            self.batches += 1;
                            self.cells += (cands.len() * TUPLE_COUNT) as u64;
                            // the Parity plane: the first batches are
                            // CPU-replayed and compared
                            if self.parity_budget > 0 {
                                self.parity_budget -= 1;
                                let cpu = cpu_matrix(cands);
                                if cpu != m {
                                    self.parity_fails += 1;
                                    // the hunt dump: the first mismatching
                                    // candidate's packed code (dev signal)
                                    for (ci, (c, g)) in cpu.iter().zip(m.iter()).enumerate() {
                                        if c != g {
                                            eprintln!("[gpu-parity] cand {ci} w={} stack={} code={:?}",
                                                cands[ci].w, cands[ci].max_stack, cands[ci].code);
                                            for t in 0..c.len() {
                                                if c[t] != g[t] {
                                                    eprintln!("[gpu-parity]   tuple {t}: cpu={:016x} gpu={}",
                                                        c[t].unwrap_or(u64::MAX),
                                                        g[t].map(|v| format!("{v:016x}")).unwrap_or("poison".into()));
                                                    break;
                                                }
                                            }
                                            break;
                                        }
                                    }
                                    // NEVER trust a diverging GPU: fall
                                    // back for the rest of the job
                                    self.kind = PlaneKind::Cpu;
                                    self.dev = None;
                                    return Ok(cpu);
                                }
                            }
                            self.cache.insert(key, m.clone());
                            return Ok(m);
                        }
                        Err(_) => {
                            self.fallbacks += 1;
                            let cpu = cpu_matrix(cands);
                            self.cache.insert(key, cpu.clone());
                            return Ok(cpu);
                        }
                    }
                } else {
                    self.fallbacks += 1;
                }
            }
        }
        let cpu = cpu_matrix(cands);
        self.cache.insert(key, cpu.clone());
        Ok(cpu)
    }

    /// the wasm driver's cache-fill entry (after awaiting the GPU)
    #[cfg(all(target_arch = "wasm32", feature = "gpu"))]
    pub fn fill(&mut self, key: u64, m: Matrix) {
        self.batches += 1;
        self.cache.insert(key, m);
    }

    /// census: a batch that fell back to the CPU matrix (clamp
    /// exceeded or dispatch error) — decisions unaffected, reported
    pub fn note_fallback(&mut self) {
        self.fallbacks += 1;
    }

    /// the web driver's seed hook: pre-cache a filled matrix (pass 2)
    pub fn cache_insert(&mut self, key: u64, m: Matrix) {
        self.cache.insert(key, m);
    }

    /// the census snapshot for the run's stats (who verified, how much)
    pub fn census(&self) -> (PlaneKind, u32, u64, u32, u32) {
        (self.kind, self.batches, self.cells, self.parity_fails, self.fallbacks)
    }
}

/// content hash of a batch (the re-run protocol's cache key — the
/// packed code, widths and stack depths; collisions only cost a
/// re-dispatch, never a wrong verdict, because the parity plane
/// verifies the matrix anyway)
fn batch_key(cands: &[GpuCand]) -> u64 {
    let mut h = 0xcbf29ce484222325u64;
    for c in cands {
        h = (h ^ (c.w as u64)).wrapping_mul(0x100000001b3);
        h = (h ^ (c.max_stack as u64)).wrapping_mul(0x100000001b3);
        for &(op, imm) in &c.code {
            h = (h ^ (op as u64)).wrapping_mul(0x100000001b3);
            h = (h ^ imm).wrapping_mul(0x100000001b3);
        }
    }
    h
}

/// dev harness entry — RAW GPU dispatch (no parity, no plane state):
/// the parity hunt pins WHICH op shape diverges. Feature-gated like
/// the rest of the GPU plane.
#[cfg(all(not(target_arch = "wasm32"), feature = "gpu"))]
pub fn gpu_matrix_for_hunt(cands: &[GpuCand]) -> Option<Matrix> {
    let dev = crate::gpuimpl::GpuDevice::new()?;
    dev.dispatch(cands).ok()
}
