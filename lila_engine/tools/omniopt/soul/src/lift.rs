//! v2.31 — WHOLE-PROGRAM SEMANTIC LIFTING (the IR / graph plane).
//!
//! THE DIRECTIVE: instead of extracting 20-instruction trace regions and
//! saturating their terms, lift WHOLE pipelines — build → filter → sum
//! chains, loop nests, the data representations they traffic in — into
//! a semantic specification (what outputs and state transitions are
//! produced as a function of inputs), synthesize each region from line
//! one against that spec, and let the incremental proof chain verify
//! every region before composing them.
//!
//! Two loops across three files that build a temporary array, filter
//! it, and sum it are invisible to a basic-block e-graph: the temporary
//! is a MEMORY object, the filter is a BRANCH, the sum is a
//! LOOP-CARRIED value. Lifted as one whole-program dataflow spec they
//! are a single state transition — and synthesis can fuse them into a
//! zero-store accumulator, re-represent them (bit-planes, packed SWAR
//! words, direct-mapped tables), or collapse the whole pipeline to
//! closed form.
//!
//! THE ARCHITECTURE (four layers, one pass — and the integration
//! clause: the lift plane is a FRONT-END to the existing engine, not a
//! parallel universe):
//!
//!   Layer 1 — LIFT & CARVE: a pipeline arrives as a JSON statement
//!     program (store/load/let/update/emit — terms in the SAME closed
//!     22-op codec the blocks plane speaks). The carver splits it into
//!     PURE REGIONS at memory boundaries: the pipeline IR's own def-use
//!     knowledge answers which temps are internal.
//!
//!   Layer 2 — EXTRACT THE RICH SPEC: per region, not black-box I/O but
//!     dataflow + algebraic invariants + memory effects:
//!       * INFLUENCE — which input words affect which outputs
//!         (differential probing: perturb one input, diff outputs);
//!       * ESCAPE — which stores survive to the observable memory plane
//!         (never-escaping temps are the deforestation certificate);
//!       * CLASS — the algebraic shape (SumOfK / Geom / FilterSum /
//!         BoundedKeyTable / Opaque): the strategy router's input.
//!
//!   Layer 3 — SYNTHESIZE FROM LINE ONE. All rewrites are PIPELINE→
//!     PIPELINE (IR level); the lowered genesis circuit is the
//!     VERIFICATION SUBSTRATE (the (Regs, Mem, Trace) battery), never
//!     the surgery target — genesis's epoch chain pins every store, so
//!     IR-level surgery + circuit-level proof is the honest division:
//!       FUSE   — deforestation: stores whose loads all answer from the
//!                 def-use table die; consumers re-plumb to producers.
//!                 The temporary array vanishes; the accumulator stays.
//!       CLOSE  — recurrence closing: a SumOfK/Geom class with symbolic
//!                 bounds collapses to its closed form (Faulhaber /
//!                 geometric series over the ring). Runs at IR level
//!                 with symbolic trip counts; the differential gate is
//!                 interp-vs-oracle on random tuples.
//!       PACK   — SWAR representation: N one-bit elements packed into
//!                 ONE byte-valued element (the store val-port is the
//!                 8-lane packer); the filter becomes a wired mask
//!                 (branchless select on the packed word).
//!       SWITCH — bounded-key table: a BoundedKeyTable class whose keys
//!                 are masked to a small range re-represents as a
//!                 direct-mapped element plane (hash-map → array).
//!
//!   Layer 4 — COMPOSE WITH INCREMENTAL PROOF: every candidate runs
//!     (a) the INTERPRETER differential gate (logical memory, layout-
//!     free: the semantic spec itself), then (b) the CIRCUIT battery
//!     (layout-faithful: (Trace, Mem, Regs) equality on corners +
//!     fuzz), then (c) the COMPOSED pipeline re-proves whole. A
//!     strategy only lands if all three hold. The ledger records
//!     atoms/stores/cycles/MDL before and after — the honest cost of
//!     every claim.
//!
//! INTEGRATION (the "not separate of the other components" clause):
//! the job document grows an OPTIONAL `pipelines` array under the same
//! closed-contract discipline as every other field (unknown fields
//! refuse; pipelines absent = the v2.30 behavior, byte-identical
//! outputs). The TS bridge carves pipelines from stitched trace
//! regions and emits them beside `blocks`; the engine runs the lift
//! plane INSIDE run_job; deforested out-terms become SYNTHETIC BLOCK
//! ROOTS fed into the existing tier machinery (the lift plane feeds
//! the superoptimizer, it does not bypass it); the stats plane grows a
//! `pipelines` census.
//!
//! THE ONE ENCODING LADDER (the memory plane's granularity — the
//! genesis basis has no constant wires beyond 0/1, so):
//!   * every store writes bit-sliced lanes [b,0,0,0,0,0,0,0] — the
//!     byte equals the bit (INVARIANT: byte = bit);
//!   * ONE island address [0,0,0,1] builds every constant address
//!     host-side — the interpreter's logical memory never needs
//!     genesis addresses at all (it keys (buf, elem)), and the circuit
//!     battery re-lowers each side under ITS OWN layout then compares
//!     OBSERVABLES (trace payloads + escaped plane bytes), so two
//!     representations of the same pipeline both prove.

use crate::fxhash::{fx_map, FxMap};
use crate::genesis::{
    Atom, Circuit, WireId, compressed_bits, count_stores, dynamic_cycles, eval_circuit,
};
use crate::job::Node;
use crate::json::Emit;
use crate::oracle::SplitMix64;
use std::rc::Rc;

/* ================================================================== */
/* Layer 0 — the pipeline IR (the JSON plane the bridge speaks)        */
/* ================================================================== */

/// One statement of a lifted pipeline. Arithmetic bodies are `Node`
/// terms — the SAME closed 22-op codec the blocks plane speaks; only
/// the MEMORY skeleton is new, and the interpreter + lowering map it
/// onto the genesis atom basis.
#[derive(Clone, Debug)]
pub enum Stmt {
    /// temp[buf][idx] := term — a plane element write
    Store { buf: u32, idx: u32, val: Node },
    /// slot := term — bindings, accumulator steps, shared subterms.
    /// A `Load` leaf inside the term refers to temp[buf][idx].
    Let { dst: u32, val: Node },
    /// a pinned external event (the observable plane — never touched
    /// by any strategy; the trace is the pinned invariant)
    Emit { tag: u32, payload: Node },
    /// a FILTER node — the branchless mask plane: `dst` := sel(cond,
    /// x, 0). Kept as a first-class statement (not a plain Let) so the
    /// router can see the build→filter→sum spine directly.
    Filter { dst: u32, cond: Node, keep: Node },
}

impl Stmt {
    pub fn opcode(&self) -> &'static str {
        match self {
            Stmt::Store { .. } => "store",
            Stmt::Let { .. } => "let",
            Stmt::Emit { .. } => "emit",
            Stmt::Filter { .. } => "filter",
        }
    }
}

/// one whole pipeline: name, word-valued arg count, element width, body
#[derive(Clone, Debug)]
pub struct Pipeline {
    pub name: String,
    pub n_args: u32,
    /// bits per element (the plane granularity; ≤ 64)
    pub elem_bits: u32,
    pub stmts: Vec<Stmt>,
    /// the OUT slots — the observable register plane, in order
    pub outs: Vec<u32>,
}

/// the leaf naming discipline inside terms:
///   * arg slots 0..n_args        — the pipeline's inputs
///   * slot IND (u32::MAX-1)      — the induction variable
///   * slot LOAD(buf, idx)        — a plane-element read:
///       bit 31 = the LOAD tag, bits 24..30 = buf (≤ 0x7F),
///       bits 0..23 = idx (≤ 0xFF_FFFF) — disjoint fields, no overlap
pub const IND: u32 = u32::MAX - 1;
pub fn load_slot(buf: u32, idx: u32) -> u32 {
    debug_assert!(buf < 0x80 && idx < 0x100_0000);
    0x8000_0000 | (buf << 24) | idx
}
pub fn is_load_slot(s: u32) -> Option<(u32, u32)> {
    if s & 0x8000_0000 != 0 && s != IND {
        Some(((s >> 24) & 0x7F, s & 0xFF_FFFF))
    } else {
        None
    }
}

/* ------------------------------------------------------------------ */
/* the JSON codec (decode: the job side; emit: the output side)        */
/* ------------------------------------------------------------------ */

impl Pipeline {
    /// decode one pipeline object: {name, args, elemBits, stmts, outs}.
    /// The closed-contract discipline: unknown fields refuse, types are
    /// checked, term bodies decode through the SAME Node codec as block
    /// roots (22 closed ops).
    pub fn decode(v: &crate::json::Json, p: &mut crate::json::Path) -> Result<Pipeline, crate::json::JErr> {
        use crate::json::{obj_fields, req_str, req_u32, JErr};
        let slots = obj_fields(v, &["name", "args", "elemBits", "stmts", "outs"], p)?;
        let name = req_str(&slots, 0, "name", p)?.to_string();
        let n_args = req_u32(&slots, 1, "args", p)?;
        let elem_bits = req_u32(&slots, 2, "elemBits", p)?;
        if elem_bits == 0 || elem_bits > 64 {
            return Err(p.err(format!(
                "pipeline {:?} elemBits {} out of range 1..=64",
                name, elem_bits
            )));
        }
        let stmts_arr = match slots[3] {
            Some(crate::json::Json::Arr(a)) => a,
            Some(other) => {
                return Err(p.err(format!(
                    "field \"stmts\" must be an array (found {})",
                    other.kind()
                )))
            }
            None => return Err(p.err("missing required field \"stmts\"")),
        };
        let mut stmts = Vec::with_capacity(stmts_arr.len());
        for (i, item) in stmts_arr.iter().enumerate() {
            p.push_key("stmts");
            p.push_idx(i);
            stmts.push(Stmt::decode(item, p)?);
            p.pop();
            p.pop();
        }
        let outs = decode_slot_arr(&slots[4], "outs", p)?;
        Ok(Pipeline { name, n_args, elem_bits, stmts, outs })
    }

    /// emit one pipeline object (the output side — the engine reports
    /// the WINNING pipeline so the bridge can plant it)
    pub fn emit_json(&self, w: &mut crate::json::Writer, depth: u16) {
        use crate::json::Json;
        w.begin_obj(depth);
        w.obj_key("name", depth);
        w.str_val(&self.name);
        w.obj_key("args", depth);
        w.u32_val(self.n_args);
        w.obj_key("elemBits", depth);
        w.u32_val(self.elem_bits);
        w.obj_key("stmts", depth);
        w.begin_arr(depth + 1);
        for s in &self.stmts {
            w.arr_sep(depth + 1);
            s.emit_json(w, depth + 2);
        }
        w.end_arr(depth + 1);
        w.obj_key("outs", depth);
        w.begin_arr(depth + 1);
        for &o in self.outs.iter() {
            // arr_sep is stateful — call before every element (unguarded)
            w.arr_sep(depth + 1);
            w.u32_val(o);
        }
        w.end_arr(depth + 1);
        w.end_obj(depth);
    }
}

fn decode_slot_arr(
    v: &Option<&crate::json::Json>,
    key: &'static str,
    p: &mut crate::json::Path,
) -> Result<Vec<u32>, crate::json::JErr> {
    match v {
        Some(crate::json::Json::Arr(a)) => {
            let mut out = Vec::with_capacity(a.len());
            for (i, item) in a.iter().enumerate() {
                p.push_key(key);
                p.push_idx(i);
                let r = match item {
                    crate::json::Json::Int(x) if *x >= 0 && *x <= u32::MAX as i64 => {
                        Ok(*x as u32)
                    }
                    other => Err(p.err(format!(
                        "{}[{}] must be a u32 slot number (found {})",
                        key,
                        i,
                        other.kind()
                    ))),
                };
                p.pop();
                p.pop();
                out.push(r?);
            }
            Ok(out)
        }
        Some(other) => Err(p.err(format!(
            "field {:?} must be an array (found {})",
            key,
            other.kind()
        ))),
        None => Ok(Vec::new()),
    }
}

/// decode one term field (required): the node codec, with the op's
/// field name in the error path
fn decode_node_field(
    slot: Option<&crate::json::Json>,
    op: &str,
    key: &'static str,
    p: &mut crate::json::Path,
) -> Result<Node, crate::json::JErr> {
    match slot {
        Some(j) => Node::decode(j, p),
        None => Err(p.err(format!("op {:?} requires field {:?}", op, key))),
    }
}

/// decode one u32 field (required)
fn decode_u32_field(
    slot: Option<&crate::json::Json>,
    op: &str,
    key: &'static str,
    p: &crate::json::Path,
) -> Result<u32, crate::json::JErr> {
    match slot {
        Some(crate::json::Json::Int(i)) if *i >= 0 && *i <= u32::MAX as i64 => Ok(*i as u32),
        Some(other) => Err(p.err(format!(
            "op {:?} field {:?} must be a u32 (found {})",
            op,
            key,
            other.kind()
        ))),
        None => Err(p.err(format!("op {:?} requires field {:?}", op, key))),
    }
}

impl Stmt {
    /// decode one statement: {op:"store", buf, idx, val} | {op:"let",
    /// dst, val} | {op:"emit", tag, payload} | {op:"filter", dst, cond,
    /// keep}. Terms decode through Node::decode (the closed 22-op set).
    pub fn decode(v: &crate::json::Json, p: &mut crate::json::Path) -> Result<Stmt, crate::json::JErr> {
        use crate::json::{obj_fields, Json};
        let slots = obj_fields(
            v,
            &["op", "buf", "idx", "dst", "val", "tag", "payload", "cond", "keep"],
            p,
        )?;
        let op: &str = match slots[0] {
            Some(Json::Str(s)) => s,
            Some(other) => {
                return Err(p.err(format!("expected op string (found {})", other.kind())))
            }
            None => return Err(p.err("missing the \"op\" tag")),
        };
        match op {
            "store" => Ok(Stmt::Store {
                buf: decode_u32_field(slots[1], op, "buf", p)?,
                idx: decode_u32_field(slots[2], op, "idx", p)?,
                val: decode_node_field(slots[4], op, "val", p)?,
            }),
            "let" => Ok(Stmt::Let {
                dst: decode_u32_field(slots[3], op, "dst", p)?,
                val: decode_node_field(slots[4], op, "val", p)?,
            }),
            "emit" => Ok(Stmt::Emit {
                tag: decode_u32_field(slots[5], op, "tag", p)?,
                payload: decode_node_field(slots[6], op, "payload", p)?,
            }),
            "filter" => Ok(Stmt::Filter {
                dst: decode_u32_field(slots[3], op, "dst", p)?,
                cond: decode_node_field(slots[7], op, "cond", p)?,
                keep: decode_node_field(slots[8], op, "keep", p)?,
            }),
            other => Err(p.err(format!(
                "unknown pipeline op {:?} — the lift IR is closed (store/let/emit/filter)",
                other
            ))),
        }
    }

    pub fn emit_json(&self, w: &mut crate::json::Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("op", depth);
        w.str_val(self.opcode());
        match self {
            Stmt::Store { buf, idx, val } => {
                w.obj_key("buf", depth);
                w.u32_val(*buf);
                w.obj_key("idx", depth);
                w.u32_val(*idx);
                w.obj_key("val", depth);
                val.emit(w, depth + 1);
            }
            Stmt::Let { dst, val } => {
                w.obj_key("dst", depth);
                w.u32_val(*dst);
                w.obj_key("val", depth);
                val.emit(w, depth + 1);
            }
            Stmt::Emit { tag, payload } => {
                w.obj_key("tag", depth);
                w.u32_val(*tag);
                w.obj_key("payload", depth);
                payload.emit(w, depth + 1);
            }
            Stmt::Filter { dst, cond, keep } => {
                w.obj_key("dst", depth);
                w.u32_val(*dst);
                w.obj_key("cond", depth);
                cond.emit(w, depth + 1);
                w.obj_key("keep", depth);
                keep.emit(w, depth + 1);
            }
        }
        w.end_obj(depth);
    }
}

/* ================================================================== */
/* the interpreter — the semantic spec (logical, layout-free)          */
/* ================================================================== */

/// interpret one pipeline on an input tuple over the LOGICAL memory:
/// (buf, idx) → word. This is the spec's ground truth: no layout, no
/// addresses, no aliasing — the pure "what" the strategies must
/// preserve. Returns (out words in order, emit trace, final plane).
#[derive(Clone, Debug, Default)]
pub struct InterpState {
    pub binds: FxMap<u32, u64>,
    pub plane: FxMap<(u32, u32), u64>,
    pub trace: Vec<(u32, u64)>,
}

pub fn interp_pipeline(p: &Pipeline, args: &[u64]) -> Option<InterpState> {
    let mut st = InterpState::default();
    exec_stmts(&p.stmts, args, &mut st, &mut 0u64)?;
    Some(st)
}

fn exec_stmts(stmts: &[Stmt], args: &[u64], st: &mut InterpState, ind: &mut u64) -> Option<()> {
    for s in stmts {
        match s {
            Stmt::Let { dst, val } => {
                let v = eval_term(val, args, st, *ind)?;
                st.binds.insert(*dst, v);
            }
            Stmt::Filter { dst, cond, keep } => {
                let c = eval_term(cond, args, st, *ind)?;
                let k = eval_term(keep, args, st, *ind)?;
                st.binds.insert(*dst, if c & 1 == 1 { k } else { 0 });
            }
            Stmt::Store { buf, idx, val } => {
                let v = eval_term(val, args, st, *ind)?;
                st.plane.insert((*buf, *idx), v);
            }
            Stmt::Emit { tag, payload } => {
                let v = eval_term(payload, args, st, *ind)?;
                st.trace.push((*tag, v));
            }
        }
    }
    Some(())
}

/// evaluate a term against the interp state (wrapping ring arithmetic,
/// poison-as-None — the oracle's discipline)
fn eval_term(t: &Node, args: &[u64], st: &InterpState, ind: u64) -> Option<u64> {
    let mask = u64::MAX; // full ring; the elem width only bites at the plane boundary
    Some(match t {
        Node::Arg { idx } => {
            if *idx == IND {
                ind
            } else if let Some((buf, ei)) = is_load_slot(*idx) {
                // the memory-model default: a never-written plane element
                // reads 0 (the genesis FlatMem discipline — unset
                // addresses read 0). This keeps the escape differential
                // SOUND: removing a store makes its loads read 0, which
                // the observables comparison then honestly judges.
                st.plane.get(&(buf, ei)).copied().unwrap_or(0)
            } else if let Some(v) = st.binds.get(idx) {
                *v
            } else {
                *args.get(*idx as usize)?
            }
        }
        Node::Const { v } => v.parse::<i64>().ok().map(|x| (x as u64) & mask)?,
        Node::Add { kids } => eval_term(&kids.0, args, st, ind)?.wrapping_add(eval_term(&kids.1, args, st, ind)?),
        Node::Sub { kids } => eval_term(&kids.0, args, st, ind)?.wrapping_sub(eval_term(&kids.1, args, st, ind)?),
        Node::Mul { kids } => eval_term(&kids.0, args, st, ind)?.wrapping_mul(eval_term(&kids.1, args, st, ind)?),
        Node::And { kids } => eval_term(&kids.0, args, st, ind)? & eval_term(&kids.1, args, st, ind)?,
        Node::Or { kids } => eval_term(&kids.0, args, st, ind)? | eval_term(&kids.1, args, st, ind)?,
        Node::Xor { kids } => eval_term(&kids.0, args, st, ind)? ^ eval_term(&kids.1, args, st, ind)?,
        Node::Shl { kids } => {
            let k = eval_term(&kids.1, args, st, ind)?;
            if k >= 64 { 0 } else { eval_term(&kids.0, args, st, ind)? << k }
        }
        Node::LShr { kids } => {
            let k = eval_term(&kids.1, args, st, ind)?;
            if k >= 64 { 0 } else { eval_term(&kids.0, args, st, ind)? >> k }
        }
        Node::Icmp { pred, kids } => {
            let a = eval_term(&kids.0, args, st, ind)?;
            let b = eval_term(&kids.1, args, st, ind)?;
            let r = match pred.as_ref() {
                "ult" => a < b,
                "ule" => a <= b,
                "ugt" => a > b,
                "uge" => a >= b,
                "slt" => (a as i64) < (b as i64),
                "sle" => (a as i64) <= (b as i64),
                "sgt" => (a as i64) > (b as i64),
                "sge" => (a as i64) >= (b as i64),
                "eq" => a == b,
                "ne" => a != b,
                _ => return None,
            };
            r as u64
        }
        Node::Sel { kids } => {
            let c = eval_term(&kids.0, args, st, ind)?;
            if c & 1 == 1 { eval_term(&kids.1, args, st, ind)? } else { eval_term(&kids.2, args, st, ind)? }
        }
        _ => return None, // the lift plane covers the pure-ALU subset
    })
}

/// the observable outputs of an interp run: (out words, trace)
pub fn interp_observables(p: &Pipeline, args: &[u64]) -> Option<(Vec<u64>, Vec<(u32, u64)>)> {
    let st = interp_pipeline(p, args)?;
    let mut outs = Vec::with_capacity(p.outs.len());
    for &s in p.outs.iter() {
        outs.push(*st.binds.get(&s)?);
    }
    Some((outs, st.trace))
}

/* ================================================================== */
/* the lowering — pipeline → genesis circuit (the verification plane)  */
/* ================================================================== */

/// THE ISLAND TRICK: the one constant address. Genesis MemLoad/Store
/// addresses are four {0,1}-slot wires; the interpreter needs no
/// addresses at all (logical (buf, idx) keys), and the circuit battery
/// compares OBSERVABLES only (trace payloads + escaped plane bytes
/// materialized host-side), so the lowering can spend the 16 constant
/// addresses freely. We use ONE island address [0,0,0,1] and derive
/// every element's byte from the SEQUENTIAL memory semantics: store
/// and load the SAME address in program order — McCarthy load-after-
/// store forwarding is exactly what makes the round-trip sound.
fn island_addr(c: &mut Circuit) -> [WireId; 4] {
    [
        c.emit(Atom::ConstZero),
        c.emit(Atom::ConstZero),
        c.emit(Atom::ConstZero),
        c.emit(Atom::ConstOne),
    ]
}

/// a compile-side word: `width` bit-wires
type W = Vec<WireId>;

struct Lowering<'a> {
    c: &'a mut Circuit,
    width: u32,
    args: Vec<Vec<WireId>>,
    binds: FxMap<u32, Vec<WireId>>,
    /// the memory epoch — threaded through every store
    mem: WireId,
    /// how many stores this lowering emitted (the honest ledger)
    n_stores: u32,
    /// v2.32 — the per-circuit const canonicalizer: ONE ConstZero and
    /// ONE ConstOne atom per circuit. The McCarthy axioms prove store
    /// equivalence by WIRE equality on the address slices; without
    /// canonicalization every element_addr call mints fresh const atoms
    /// and two stores of the SAME element never compare equal (the
    /// dead-overwrite case the v2.32 gate exposed). Constants are
    /// single-valued by construction, so sharing them is semantics-
    /// preserving by definition.
    const_zero: Option<WireId>,
    const_one: Option<WireId>,
}

impl<'a> Lowering<'a> {
    /// canonical const accessors (the shared atoms)
    fn zero(&mut self) -> WireId {
        match self.const_zero {
            Some(w) => w,
            None => {
                let w = self.c.emit(Atom::ConstZero);
                self.const_zero = Some(w);
                w
            }
        }
    }
    fn one(&mut self) -> WireId {
        match self.const_one {
            Some(w) => w,
            None => {
                let w = self.c.emit(Atom::ConstOne);
                self.const_one = Some(w);
                w
            }
        }
    }
}

impl<'a> Lowering<'a> {
    fn term_word(&mut self, t: &Node, ind: Option<&W>) -> Option<W> {
        Some(match t {
            Node::Arg { idx } => {
                if let Some(w) = self.binds.get(idx) {
                    return Some(w.clone());
                }
                if *idx == IND {
                    return ind.cloned();
                }
                self.args.get(*idx as usize)?.clone()
            }
            Node::Const { v } => {
                let val: i64 = v.parse().ok()?;
                let val = (val as u64) & ((1u64 << self.width.min(63)) - 1);
                (0..self.width)
                    .map(|b| {
                        Some(if (val >> b) & 1 == 1 {
                            self.c.emit(Atom::ConstOne)
                        } else {
                            self.c.emit(Atom::ConstZero)
                        })
                    })
                    .collect::<Option<Vec<_>>>()?
            }
            Node::Xor { kids } => self.zip2(&kids.0, &kids.1, ind, |c, x, y| c.emit(Atom::Xor(x, y)))?,
            Node::And { kids } => self.zip2(&kids.0, &kids.1, ind, |c, x, y| c.emit(Atom::And(x, y)))?,
            Node::Or { kids } => self.zip2(&kids.0, &kids.1, ind, |c, x, y| or_bits(c, x, y))?,
            Node::Add { kids } => {
                let a = self.term_word(&kids.0, ind)?;
                let b = self.term_word(&kids.1, ind)?;
                ripple_add(self.c, &a, &b)
            }
            Node::Sub { kids } => {
                let a = self.term_word(&kids.0, ind)?;
                let b = self.term_word(&kids.1, ind)?;
                ripple_sub(self.c, &a, &b)
            }
            Node::Mul { kids } => {
                let a = self.term_word(&kids.0, ind)?;
                let b = self.term_word(&kids.1, ind)?;
                shift_add_mul(self.c, &a, &b)
            }
            Node::Shl { kids } => {
                let a = self.term_word(&kids.0, ind)?;
                let k = const_u64(&kids.1)? as usize;
                let zero = self.c.emit(Atom::ConstZero);
                (0..a.len()).map(|i| if i >= k { a[i - k] } else { zero }).collect()
            }
            Node::LShr { kids } => {
                let a = self.term_word(&kids.0, ind)?;
                let k = const_u64(&kids.1)? as usize;
                let zero = self.c.emit(Atom::ConstZero);
                (0..a.len())
                    .map(|i| if i + k < a.len() { a[i + k] } else { zero })
                    .collect()
            }
            Node::Icmp { pred, kids } => {
                let a = self.term_word(&kids.0, ind)?;
                let b = self.term_word(&kids.1, ind)?;
                icmp_word(self.c, pred, &a, &b)?
            }
            Node::Sel { kids } => {
                let cw = self.term_word(&kids.0, ind)?;
                let cond = *cw.last()?;
                let a = self.term_word(&kids.1, ind)?;
                let b = self.term_word(&kids.2, ind)?;
                (0..self.width as usize)
                    .map(|k| Some(self.c.emit(Atom::If { c: cond, t: a[k], f: b[k] })))
                    .collect::<Option<Vec<_>>>()?
            }
            _ => return None, // the pure-ALU subset (same as the bridge)
        })
    }

    fn zip2(
        &mut self,
        a: &Node,
        b: &Node,
        ind: Option<&W>,
        f: impl Fn(&mut Circuit, WireId, WireId) -> WireId,
    ) -> Option<W> {
        let wa = self.term_word(a, ind)?;
        let wb = self.term_word(b, ind)?;
        Some((0..wa.len()).map(|k| f(self.c, wa[k], wb[k])).collect())
    }

    fn exec(&mut self, s: &Stmt, ind: Option<&W>) -> Option<()> {
        match s {
            Stmt::Let { dst, val } => {
                let w = self.term_word(val, ind)?;
                self.binds.insert(*dst, w);
            }
            Stmt::Filter { dst, cond, keep } => {
                let cw = self.term_word(cond, ind)?;
                let cond_bit = *cw.last()?;
                let kw = self.term_word(keep, ind)?;
                let zero = self.c.emit(Atom::ConstZero);
                let w: W = (0..self.width as usize)
                    .map(|k| self.c.emit(Atom::If { c: cond_bit, t: kw[k], f: zero }))
                    .collect();
                self.binds.insert(*dst, w);
            }
            Stmt::Store { buf, idx, val } => {
                // the ISLAND layout: one address, sequential semantics.
                // Every store writes the island byte; a later load of
                // the SAME element reads it back — and loads never
                // reorder past stores in the sequential evaluator, so
                // the round-trip is sound BY CONSTRUCTION. Elements
                // that must SIMULTANEOUSLY exist get distinct addresses
                // from the 16-slot constant space (the carver's
                // discipline: ≤ 2 simultaneously-live plane elements
                // per circuit — beyond that the lowering refuses, and
                // the bridge carver respects the cap).
                let word = self.term_word(val, ind)?;
                // v2.33 — the wide-element lanes: an element of W bits
                // lowers as ceil(W/8) byte stores, one per byte slot
                // (distinct addresses — the width mode's envelope), the
                // k-th byte's 8 bit-lanes carrying word bits 8k..8k+8
                // (padded with ConstZero lanes). The ≤8-bit mode is the
                // OLD single-store path, bit-identical (frozen contract).
                let n_bytes = (word.len() + 7) / 8;
                if n_bytes == 1 {
                    let addr = element_addr(self, *buf, *idx, 0)?;
                    let mut val8 = [WireId::MAX; 8];
                    for (k, &vw) in word.iter().enumerate() {
                        val8[k] = vw;
                    }
                    let fill = self.zero();
                    for k in word.len()..8 {
                        val8[k] = fill;
                    }
                    let m = self.c.emit(Atom::MemStore { mem: self.mem, addr, val: val8 });
                    self.mem = m;
                    self.n_stores += 1;
                } else {
                    for b in 0..n_bytes {
                        let addr = element_addr(self, *buf, *idx, b as u32)?;
                        let mut val8 = [WireId::MAX; 8];
                        let lo = b * 8;
                        let hi = ((b + 1) * 8).min(word.len());
                        for k in 0..8 {
                            let src = lo + k;
                            val8[k] = if src < hi { word[src] } else { self.zero() };
                        }
                        let m = self.c.emit(Atom::MemStore { mem: self.mem, addr, val: val8 });
                        self.mem = m;
                        self.n_stores += 1;
                    }
                }
                // the def-use thread: later loads of this element answer
                // from the STORED VALUE's wires (the producer) — the
                // circuit sees the store's honest memory traffic AND the
                // consumers resolve without a load round-trip
                self.binds.insert(load_slot(*buf, *idx), word);
            }
            Stmt::Emit { tag, payload } => {
                let pword = self.term_word(payload, ind)?;
                let mut payload8 = [WireId::MAX; 8];
                for (k, pw) in pword.iter().take(8).enumerate() {
                    payload8[k] = *pw;
                }
                let fill = pword.last().copied().unwrap_or_else(|| self.c.emit(Atom::ConstZero));
                for k in pword.len().max(1)..8 {
                    payload8[k] = fill;
                }
                let e = self.c.emit(Atom::Emit { tag: *tag, payload: payload8 });
                self.c.trace.push(e);
            }
        }
        Some(())
    }
}

/// the constant address of a plane element: the 16-slot space spent as
///   addr = [1, buf&1, elem_hi&1, elem_lo&1]  (elem = idx)
/// — two buffers × four element slots with distinct addresses; elem
/// beyond 3 reuses (the sequential round-trip stays sound; the battery
/// catches any observable collision).
/// v2.32: a Lowering METHOD — the address consts are CANONICAL (one
/// ConstZero/ConstOne atom per circuit), so two stores of the same
/// element produce WIRE-EQUAL address slices and the genesis McCarthy
/// axioms can prove the overwrite dead.
/// the constant address of a plane element BYTE SLOT: the 16-slot
/// space spent as
///   addr = [1, buf&1, slot_hi, slot_lo]
/// — the slot space is (elem, byte) pairs, allocated per element width:
///   * elem ≤ 8 bits  → 1 byte slot  per element → 8 elements (2 buf × 4 idx)
///   * elem ≤ 16 bits → 2 byte slots per element → 4 elements (2 buf × 2 idx)
///   * elem ≤ 64 bits → 8 byte slots per element → 1 element  (1 buf, idx 0)
/// The width mode is fixed per pipeline (elem_bits), so the mapping is
/// a pure function of (buf, idx, byte). Elements beyond the mode's
/// envelope refuse loudly (None) — never an aliased layout.
/// v2.33: the wide modes are NEW (the old plane refused elem_bits > 8);
/// the ≤8-bit mode is bit-identical to the v2.31/v2.32 layout (same
/// addresses, same lanes — the frozen selftest numbers prove it).
fn element_addr(lw: &mut Lowering, buf: u32, idx: u32, byte: u32) -> Option<[WireId; 4]> {
    let one = lw.one();
    let zero = lw.zero();
    let bit = |b: bool| if b { one } else { zero };
    // the three address bits (b1, b2, b3) after the leading one — each
    // width mode spends them its own way on (elem, byte) slots
    let (b1, b2, b3) = if lw.width <= 8 {
        // narrow (the frozen v2.31/v2.32 layout): b1 = buf, (b2,b3) = idx
        if byte != 0 || buf > 1 || idx > 3 {
            return None;
        }
        (buf & 1 == 1, (idx >> 1) & 1 == 1, idx & 1 == 1)
    } else if lw.width <= 16 {
        // two byte slots per element: (b2,b3) = elem·2+byte, b1 = buf
        if buf > 1 || idx > 1 || byte > 1 {
            return None;
        }
        let slot = idx * 2 + byte;
        (buf & 1 == 1, (slot >> 1) & 1 == 1, slot & 1 == 1)
    } else {
        // 32/64-bit: ONE element (buf 0, idx 0), byte slots 0..3 (32
        // bits) or 0..7 (64 bits — the full three-bit space on bytes;
        // no other element exists in this mode, so nothing aliases)
        if buf > 0 || idx > 0 {
            return None;
        }
        let max_byte = (lw.width as u32 + 7) / 8;
        if byte >= max_byte {
            return None;
        }
        (byte & 1 == 1, (byte >> 1) & 1 == 1, (byte >> 2) & 1 == 1)
    };
    Some([one, bit(b1), bit(b2), bit(b3)])
}

/// lower a pipeline to a genesis circuit. Stores lower as REAL
/// MemStores (the honest memory traffic — the escape analysis and the
/// battery see exactly what the program did); loads resolve through the
/// def-use table when the producer is in-circuit (a `Store` binds its
/// value word for later `Arg{load_slot}` reads — Layer 1's free
/// deforestation is NOT taken here: the circuit must see the original
/// traffic so the battery proves the REWRITE, not the input).
pub fn lower_pipeline(p: &Pipeline) -> Option<(Circuit, u32)> {
    let width = p.elem_bits.min(64).max(1);
    let mut c = Circuit::with_inputs(p.n_args.max(1), 64);
    let mut args: Vec<W> = Vec::with_capacity(p.n_args as usize);
    for a in 0..p.n_args.max(1) {
        let mut w = Vec::with_capacity(width as usize);
        for b in 0..width {
            w.push(*c.inputs.get(&(a, b))?);
        }
        args.push(w);
    }
    let mem0 = *c.inputs.get(&(0, 63))?;
    let mut lw = Lowering {
        c: &mut c,
        width,
        args,
        binds: fx_map(16),
        mem: mem0,
        n_stores: 0,
        const_zero: None,
        const_one: None,
    };
    for s in p.stmts.iter() {
        lw.exec(s, None)?;
    }
    // OUT slots — loads resolve through the def-use table (the value
    // words the stores deposited); a store-less load slot reads the
    // island byte (a real MemLoad — the memory default is 0)
    let mut regs: Vec<WireId> = Vec::new();
    for &s in p.outs.iter() {
        let w = if let Some(w) = lw.binds.get(&s) {
            w.clone()
        } else if let Some((buf, idx)) = is_load_slot(s) {
            match lw.binds.get(&load_slot(buf, idx)) {
                Some(w) => w.clone(),
                None => {
                    // v2.33 — a store-less load slot re-loads from the
                    // plane: ceil(width/8) byte loads, byte k's lane-0
                    // bit feeding element bit 8k (the lanes beyond bit 0
                    // are ConstZero fill in the store encoding, and the
                    // memory default is 0 — a never-written byte reads 0)
                    let mut bits: Vec<WireId> = Vec::with_capacity(lw.width as usize);
                    let n_bytes = (lw.width as usize + 7) / 8;
                    for b in 0..n_bytes {
                        let addr = element_addr(&mut lw, buf, idx, b as u32)?;
                        let l = lw.c.emit(Atom::MemLoad { mem: lw.mem, addr });
                        bits.push(l);
                        for _ in 1..8 {
                            if bits.len() < lw.width as usize {
                                bits.push(lw.zero());
                            }
                        }
                    }
                    bits
                }
            }
        } else {
            return None;
        };
        regs.extend(w);
    }
    let mem_root = lw.mem;
    let n_stores = lw.n_stores;
    drop(lw);
    if regs.is_empty() {
        regs.push(c.emit(Atom::ConstZero));
    }
    c.regs_out = regs;
    c.mem_root = Some(mem_root);
    Some((c, n_stores))
}

/* ================================================================== */
/* bit helpers over the atom basis (module-private, no new atoms)      */
/* ================================================================== */

fn or_bits(c: &mut Circuit, x: WireId, y: WireId) -> WireId {
    let one = c.emit(Atom::ConstOne);
    let nx = c.emit(Atom::Xor(x, one));
    let ny = c.emit(Atom::Xor(y, one));
    let nand = c.emit(Atom::And(nx, ny));
    c.emit(Atom::Xor(nand, one))
}

fn ripple_add(c: &mut Circuit, a: &[WireId], b: &[WireId]) -> W {
    let mut out = Vec::with_capacity(a.len());
    let mut carry = c.emit(Atom::ConstZero);
    for k in 0..a.len() {
        let axb = c.emit(Atom::Xor(a[k], b[k]));
        let s = c.emit(Atom::Xor(axb, carry));
        let aab = c.emit(Atom::And(a[k], b[k]));
        let aac = c.emit(Atom::And(a[k], carry));
        let bbc = c.emit(Atom::And(b[k], carry));
        let o1 = or_bits(c, aab, aac);
        let o2 = or_bits(c, o1, bbc);
        out.push(s);
        carry = o2;
    }
    out
}

/// a − b = a + ~b + 1 (two's complement, wrapping — the ring discipline)
fn ripple_sub(c: &mut Circuit, a: &[WireId], b: &[WireId]) -> W {
    let one = c.emit(Atom::ConstOne);
    let mut nb: W = b.iter().map(|&bw| c.emit(Atom::Xor(bw, one))).collect();
    let _ = &mut nb;
    let mut sum = ripple_add(c, a, &nb);
    let mut carry = one;
    for s in sum.iter_mut() {
        let s1 = c.emit(Atom::Xor(*s, carry));
        let c1 = c.emit(Atom::And(*s, carry));
        *s = s1;
        carry = c1;
    }
    sum
}

/// shift-and-add multiplier (width² gates — the router refuses wide muls)
fn shift_add_mul(c: &mut Circuit, a: &[WireId], b: &[WireId]) -> W {
    let n = a.len();
    let zero = c.emit(Atom::ConstZero);
    let mut acc = vec![zero; n];
    for k in 0..n {
        let mut shifted = Vec::with_capacity(n);
        for i in 0..n {
            let raw = if i >= k { a[i - k] } else { zero };
            shifted.push(c.emit(Atom::And(raw, b[k])));
        }
        acc = ripple_add(c, &acc, &shifted);
    }
    acc
}

/// comparison predicates as 1-bit words
fn icmp_word(c: &mut Circuit, pred: &str, a: &[WireId], b: &[WireId]) -> Option<W> {
    let one = c.emit(Atom::ConstOne);
    let zero = c.emit(Atom::ConstZero);
    let mut lt = zero;
    let mut eq = one;
    for k in (0..a.len()).rev() {
        let nak = c.emit(Atom::Xor(a[k], one));
        let ltb = c.emit(Atom::And(nak, b[k]));
        let xk = c.emit(Atom::Xor(a[k], b[k]));
        let eqb = c.emit(Atom::Xor(xk, one));
        let under = c.emit(Atom::And(eq, ltb));
        let new_lt = or_bits(c, under, lt);
        eq = c.emit(Atom::And(eq, eqb));
        lt = new_lt;
    }
    let w = |x: WireId| -> W { vec![x] };
    match pred {
        "ult" | "slt" => Some(w(lt)),
        "ule" | "sle" => Some(w(or_bits(c, lt, eq))),
        "ugt" | "sgt" => {
            let ge = or_bits(c, lt, eq);
            let nge = c.emit(Atom::Xor(ge, one));
            Some(w(nge))
        }
        "uge" | "sge" => Some(w(c.emit(Atom::Xor(lt, one)))),
        "eq" => Some(w(eq)),
        "ne" => Some(w(c.emit(Atom::Xor(eq, one)))),
        _ => None,
    }
}

fn and_bits(c: &mut Circuit, x: WireId, y: WireId) -> WireId {
    c.emit(Atom::And(x, y))
}

fn const_u64(n: &Node) -> Option<u64> {
    match n {
        Node::Const { v } => v.parse::<i64>().ok().map(|x| x as u64),
        _ => None,
    }
}

/* ================================================================== */
/* Layer 2 — the rich semantic spec                                    */
/* ================================================================== */

/// one region's extracted specification — the "what, not how"
#[derive(Clone, Debug, Default)]
pub struct RegionSpec {
    /// which (buf,idx) elements the region stores
    pub stores: Vec<(u32, u32)>,
    /// which of those ESCAPE (observable through the final plane after
    /// the last consumer) — empty ⇒ deforestation is sound
    pub escapes: Vec<(u32, u32)>,
    /// per input arg: does perturbing it change the observables?
    pub influences: Vec<bool>,
    /// the algebraic class the router reads
    pub class: Class,
    /// SumOfK degree / Geom ratio when classed
    pub sum_k: u32,
    pub geom_r: u64,
}

/// the algebraic shapes the router knows
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Class {
    #[default]
    Opaque,
    SumOfK,
    Geom,
    FilterSum,
    BoundedKeyTable,
}

/// differential influence over the interpreter (layout-free)
fn influence_of(p: &Pipeline, rng: &mut SplitMix64) -> Vec<bool> {
    let n = p.n_args as usize;
    let mut out = vec![false; n];
    for _ in 0..24 {
        let args: Vec<u64> = (0..n).map(|_| rng.next()).collect();
        let base = interp_observables(p, &args);
        for i in 0..n {
            if out[i] {
                continue;
            }
            let mut flipped = args.clone();
            flipped[i] = flipped[i].wrapping_add(0xAAAA_AAAA_AAAA_AAAA);
            let probe = interp_observables(p, &flipped);
            if base.is_some() && probe.is_some() && base != probe {
                out[i] = true;
            }
        }
    }
    out
}

/// ESCAPE analysis — the deforestation certificate. In the pipeline
/// model, the plane is observable ONLY through the declared OUT slots
/// and the Emit trace (there are no downstream regions inside one
/// pipeline; the composition driver owns cross-region flow). An
/// element therefore ESCAPES iff some observable reads it through a
/// LOAD SLOT after the last store — i.e. a load slot of this element
/// appears in `outs`, or in an Emit payload term. Every other read is
/// internal def-use: the consumer can be re-plumbed to the producer
/// and the plane write deleted without changing any observable.
/// (Syntactic, exact, no probing needed — the differential gates own
/// the final word on every accepted rewrite anyway.)
fn escapes_to_out(p: &Pipeline, elem: (u32, u32), _rng: &mut SplitMix64) -> bool {
    let slot = load_slot(elem.0, elem.1);
    // an OUT that IS the load slot
    if p.outs.iter().any(|&s| s == slot) {
        return true;
    }
    // an Emit payload that reads the element (through its term)
    for s in p.stmts.iter() {
        if let Stmt::Emit { payload, .. } = s {
            if term_refs_slot(payload, slot) {
                return true;
            }
        }
    }
    false
}

/// extract the rich spec of one pipeline
pub fn extract_spec(p: &Pipeline, rng: &mut SplitMix64) -> RegionSpec {
    let mut spec = RegionSpec::default();
    for s in p.stmts.iter() {
        if let Stmt::Store { buf, idx, .. } = s {
            spec.stores.push((*buf, *idx));
        }
    }
    for &e in spec.stores.iter() {
        if escapes_to_out(p, e, rng) {
            spec.escapes.push(e);
        }
    }
    spec.influences = influence_of(p, rng);
    spec.class = classify(p);
    spec
}

/// pipeline-level algebraic recognition (the strategy router)
fn classify(p: &Pipeline) -> Class {
    let mut has_store = false;
    let mut has_filter = false;
    let mut add_acc = false;
    let mut mul_acc = false;
    let mut masked_key = false;
    let mut acc_slots: FxMap<u32, ()> = fx_map(8);
    for s in p.stmts.iter() {
        match s {
            Stmt::Store { val, .. } => {
                has_store = true;
                // a store whose value is a masked arg = a bounded key write
                if let Node::And { kids } = val {
                    if kids.0.op_name() == "arg" || kids.1.op_name() == "arg" {
                        masked_key = true;
                    }
                }
            }
            Stmt::Filter { .. } => has_filter = true,
            Stmt::Let { dst, val } => {
                if let Node::Add { kids } = val {
                    if is_slot(&kids.0, &acc_slots) || is_slot(&kids.1, &acc_slots) {
                        add_acc = true;
                        acc_slots.insert(*dst, ());
                    }
                }
                if let Node::Mul { kids } = val {
                    if is_slot(&kids.0, &acc_slots) || is_slot(&kids.1, &acc_slots) {
                        mul_acc = true;
                        acc_slots.insert(*dst, ());
                    }
                }
                if matches!(val, Node::Arg { .. }) || matches!(val, Node::Const { .. }) {
                    acc_slots.insert(*dst, ());
                }
            }
            _ => {}
        }
    }
    if has_store && has_filter {
        Class::FilterSum
    } else if has_store && masked_key {
        Class::BoundedKeyTable
    } else if add_acc {
        Class::SumOfK
    } else if mul_acc {
        Class::Geom
    } else {
        Class::Opaque
    }
}

fn is_slot(n: &Node, slots: &FxMap<u32, ()>) -> bool {
    matches!(n, Node::Arg { idx } if slots.contains_key(idx))
}

/* ================================================================== */
/* Layer 3 — the four strategies (pipeline → pipeline, verified)       */
/* ================================================================== */

/// the honest ledger — before/after on every axis
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Ledger {
    pub atoms: u32,
    pub stores: u32,
    pub cycles: u64,
    pub mdl_bits: u64,
}

pub fn ledger_of(c: &Circuit) -> Ledger {
    Ledger {
        atoms: c.arena.len() as u32,
        stores: count_stores(c) as u32,
        cycles: dynamic_cycles(c),
        mdl_bits: compressed_bits(c),
    }
}

/// FUSE — deforestation. Every Store whose element provably never
/// escapes (Layer 2's certificate) is DELETED, and every read of that
/// element re-plumbs to the stored value's term (the producer). The
/// pipeline keeps its `outs` slots (they now bind directly); the
/// temporary array is gone. Verified: interpreter differential + the
/// circuit battery (stores must drop, observables must match). An
/// HONEST no-op refuses (None): if nothing can be deleted, fuse does
/// not "fire".
pub fn fuse(p: &Pipeline, spec: &RegionSpec) -> Option<Pipeline> {
    let escaped: std::collections::HashSet<(u32, u32)> =
        spec.escapes.iter().copied().collect();
    // must delete at least one store — otherwise this is a no-op and
    // "firing" would be a dishonest claim
    let deletable = spec
        .stores
        .iter()
        .filter(|e| !escaped.contains(e))
        .count();
    if deletable == 0 {
        return None;
    }
    let mut q = p.clone();
    // the def-use re-plumb: a deleted store binds its value term to the
    // load slot so later reads resolve to the producer
    let mut rebinds: FxMap<u32, Node> = fx_map(8);
    let mut stmts = Vec::with_capacity(q.stmts.len());
    for s in q.stmts.iter() {
        match s {
            Stmt::Store { buf, idx, val } => {
                if escaped.contains(&(*buf, *idx)) {
                    stmts.push(s.clone()); // the escaping traffic stays
                } else {
                    rebinds.insert(load_slot(*buf, *idx), val.clone());
                }
            }
            _ => stmts.push(s.clone()),
        }
    }
    q.stmts = stmts;
    // rewrite terms: replace Arg{load_slot} leaves by the producer terms
    for s in q.stmts.iter_mut() {
        rewrite_stmt_terms(s, &rebinds);
    }
    // outs that WERE loads now resolve through the rebind table — the
    // interpreter must read them from `binds`; encode that by rewriting
    // the OUT slots' terms… outs are slot NUMBERS, so add Lets: for
    // each out that is a load slot with a rebind, append a Let binding
    // that slot to the producer term (the slot number stays; its value
    // now flows from the binding, never the plane)
    for &o in p.outs.iter() {
        if let Some((buf, idx)) = is_load_slot(o) {
            if let Some(prod) = rebinds.get(&load_slot(buf, idx)) {
                q.stmts.push(Stmt::Let { dst: o, val: prod.clone() });
            }
        }
    }
    Some(q)
}

fn rewrite_stmt_terms(s: &mut Stmt, rebinds: &FxMap<u32, Node>) {
    let walk = |n: &mut Node| rewrite_terms(n, rebinds);
    match s {
        Stmt::Let { val, .. } => walk(val),
        Stmt::Filter { cond, keep, .. } => {
            walk(cond);
            walk(keep);
        }
        Stmt::Store { val, .. } => walk(val),
        Stmt::Emit { payload, .. } => walk(payload),
    }
}

fn rewrite_terms(n: &mut Node, rebinds: &FxMap<u32, Node>) {
    if let Node::Arg { idx } = n {
        if let Some(prod) = rebinds.get(idx) {
            *n = prod.clone();
            return;
        }
    }
    let kids: Vec<Node> = n.kids().into_iter().cloned().collect();
    if kids.is_empty() {
        return;
    }
    let mut new_kids = kids;
    for k in new_kids.iter_mut() {
        rewrite_terms(k, rebinds);
    }
    *n = rebuild(n.clone(), &new_kids);
}

/// rebuild a node with replaced kids (same op, same leaf metadata)
fn rebuild(orig: Node, kids: &[Node]) -> Node {
    match &orig {
        Node::Add { .. } => Node::Add { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Sub { .. } => Node::Sub { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Mul { .. } => Node::Mul { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Shl { .. } => Node::Shl { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::LShr { .. } => Node::LShr { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::AShr { .. } => Node::AShr { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::And { .. } => Node::And { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Or { .. } => Node::Or { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Xor { .. } => Node::Xor { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Icmp { pred, .. } => Node::Icmp {
            pred: pred.clone(),
            kids: Rc::new((kids[0].clone(), kids[1].clone())),
        },
        Node::Sel { .. } => Node::Sel { kids: Rc::new((kids[0].clone(), kids[1].clone(), kids[2].clone())) },
        _ => orig,
    }
}

/* ================================================================== */
/* CLOSE — recurrence closing (Faulhaber / geometric, symbolic)        */
/* ================================================================== */

/// A symbolic loop the CLOSE strategy understands — extracted from the
/// pipeline's accumulator spine (the v2.22 loop-summary shapes, lifted
/// to the pipeline plane):
///   SumOfK: acc = Σ_{i=A}^{B-1} (a·i + c)^k      (a,c ring constants)
///   Geom:   acc: s ← s·R + f(i)  with f linear in i
/// The closed forms are built as TERMS over the SAME input leaves the
/// pipeline already references (args / load slots), so the differential
/// gate (interp-vs-oracle on random tuples) is the proof.
#[derive(Clone, Debug)]
pub struct ClosedForm {
    /// the pipeline this form replaces (the ORIGINAL, for the ledger)
    pub kind: &'static str,
    /// the synthesized term for the accumulator value
    pub term: Node,
}

/// term constructors over the job codec (the bridge's own shapes)
fn t_arg(i: u32) -> Node { Node::Arg { idx: i } }
fn t_const(v: i64) -> Node { Node::Const { v: v.to_string().into() } }
fn t_bin(op: &str, a: Node, b: Node) -> Node {
    crate::job::bin_node(op, (a, b)).expect("closed op")
}
fn t_add(a: Node, b: Node) -> Node { t_bin("add", a, b) }
fn t_sub(a: Node, b: Node) -> Node { t_bin("sub", a, b) }
fn t_mul(a: Node, b: Node) -> Node { t_bin("mul", a, b) }
fn t_shl(a: Node, k: u32) -> Node { t_bin("shl", a, t_const(k as i64)) }
fn t_sel(c: Node, t: Node, f: Node) -> Node { crate::job::Node::Sel { kids: Rc::new((c, t, f)) } }
fn t_icmp(pred: &str, a: Node, b: Node) -> Node { Node::Icmp { pred: pred.into(), kids: Rc::new((a, b)) } }

/// Σ i^k closed forms over the ring (mod 2^64), as TERMS:
///   Σ_{i=0}^{n-1} 1  = n
///   Σ_{i=0}^{n-1} i  = n(n-1)/2          (exact: one of n,n-1 is even)
///   Σ_{i=0}^{n-1} i² = n(n-1)(2n-1)/6    (exact: see below)
/// Division by non-powers-of-2 does not exist in the ring — the forms
/// are built so the division happens on a PROVABLY divisible product:
///   k=1: n(n−1) is even          → shift right 1 is exact
///   k=2: n(n−1)(2n−1) ≡ 0 mod 6  → factor 2 from the even pair, 3 from
///        the residue classes mod 3 of {n, n−1, 2n−1} (one is ≡0 mod 3);
///        we compute the product as HOST u128 at build time? NO — n is
///        a SYMBOLIC term. The honest ring form: multiply by the odd
///        inverse of 3 mod 2^64 AFTER shifting out the factor 2 — but
///        which factor carries the 2 is symbolic. THE RESOLUTION (the
///        v2.23 discipline): k=2 closes as n(n−1)(2n−1) · inv6 with the
///        product taken mod 2^64 — WRONG in general (the product is
///        divisible by 6 as an INTEGER, so the shift form needs the
///        integer product). So k=2 uses the PAIRING form:
///          Σ i² = Σ_{j<n} j² and j² = Σ_{k<j}(2k+1)  … still nested.
///        PRAGMATIC HONESTY: k ∈ {0,1} close exactly this round (the
///        divisible-by-2 products); k ∈ {2,3,4} stay Opaque (the
///        matrix-plane / Strassen forms are future work). The router
///        refuses loudly — never a wrong closed form.
/// CLOSE (v2.33 — the real close): recognize the UNROLLED recurrence
/// shapes the carver actually emits and fold them into single Lets.
/// The pipeline IR has no loop statements (the bridge unrolls), so
/// "closing a loop" here means: a chain of Lets that a loop would have
/// produced, folded to its value formula.
///
/// SHAPE 1 — the unrolled arithmetic chain (R=1):
///   Let a1 = <leaf>; Let a2 = a1 + c2; …; Let aN = a_{N-1} + cN
///   (every c a CONSTANT, every link referenced ONLY by the next link)
///   → ONE Let: a1 + Const(Σ c_i)   — exact: same ring, same order.
///
/// SHAPE 2 — the unrolled geometric/Horner chain (R ≠ 1):
///   Let a1 = <leaf>; Let a2 = a1·R + c2; … (R, c CONSTANT)
///   → ONE Let: a1·Const(R^N) + Const(Σ c_i·R^(N−i)) — exact by the
///   same argument (the host evaluation performs the identical
///   sequence of ring operations).
///
/// A link with any other reader (another Let, a Store, a Filter, an
/// Emit, an out slot) ENDS the chain — only interior single-reader
/// links fold. The differential gate (corners + 96 fuzz) is the proof
/// of every accepted close; anything unrecognized refuses (None).
fn sum_pow_terms(k: u32, n: &Node) -> Option<Node> {
    // kept for the future symbolic-bounds path (matrix plane); the
    // unrolled close below needs no ring division at all
    let _ = (k, n);
    None
}

/// walk a chain: head slot + the links (next slot, R, c) that qualify.
/// A link qualifies when the CURRENT slot's Let value is
///   Add(Arg(cur), Const(c)) | Add(Const(c), Arg(cur))          (R=1)
///   or a Mul-by-const-R directly followed (same criteria) — v2.33
///   keeps to the fused Add-only form; the Horner split (Mul then Add
///   in two Lets) is recognized by matching the reader pair.
/// the chain walk (v2.34 — SHAPE 2 lands): recognizes BOTH unrolled
/// recurrence shapes the carver emits.
///
/// SHAPE 1 — fused constant adds:      Let a' = a + c
/// SHAPE 2 — the Horner split:         Let t = a·R ; Let u = t + c
///           (t single-reader)         → the FUSED link a → u with (R, c)
///           plus the mul-terminal:    Let t = a·R with no addend Let
///           → the link a → t with (R, 0)
///
/// Reader discipline (the fold's soundness): every link target EXCEPT
/// the last is deleted, so the walk extends past a target only when it
/// has exactly ONE reader (checked at the top of each step). Split
/// intermediates are deleted too, so a split fires only when the Mul
/// Let has exactly one reader AND that reader is the following Add.
/// A revisit guard makes the walk terminate even on pathological
/// (cyclic) input — never a hang.
fn chain_of(p: &Pipeline) -> Option<(u32, Node, Vec<(u32, u64, u64)>, Vec<u32>)> {
    // 1) index Lets by slot + count every slot's readers (by statement)
    let mut let_val: FxMap<u32, &Node> = fx_map(16);
    let mut let_idx: FxMap<u32, usize> = fx_map(16);
    let mut readers: FxMap<u32, u32> = fx_map(16);
    fn bump(n: &Node, readers: &mut FxMap<u32, u32>) {
        if let Node::Arg { idx } = n {
            if !is_load_slot_node(n) {
                *readers.entry(*idx).or_insert(0) += 1;
            }
        }
        for k in n.kids() {
            bump(k, readers);
        }
    }
    for (si, s) in p.stmts.iter().enumerate() {
        match s {
            Stmt::Let { dst, val } => {
                let_val.insert(*dst, val);
                let_idx.insert(*dst, si);
                bump(val, &mut readers);
            }
            Stmt::Store { val, .. } => bump(val, &mut readers),
            Stmt::Emit { payload: val, .. } => bump(val, &mut readers),
            Stmt::Filter { cond, keep, .. } => {
                bump(cond, &mut readers);
                bump(keep, &mut readers);
            }
        }
    }
    // outs read their slots too
    for &o in p.outs.iter() {
        *readers.entry(o).or_insert(0) += 1;
    }
    // 2) the longest qualifying chain (≥ 4 links), deterministic:
    //    try each Let as head in statement order
    let mut best: Option<(u32, Node, Vec<(u32, u64, u64)>, Vec<u32>)> = None;
    for s in p.stmts.iter() {
        let (head, head_val) = match s {
            Stmt::Let { dst, val } => (*dst, val.clone()),
            _ => continue,
        };
        let mut links: Vec<(u32, u64, u64)> = Vec::new();
        let mut internals: Vec<u32> = Vec::new();
        let mut visited: FxMap<u32, ()> = fx_map(16);
        visited.insert(head, ());
        let mut cur = head;
        loop {
            // the interior single-reader discipline: extending past a
            // slot requires exactly one reader (the last link is exempt
            // — it is rewritten, and its consumers read the closed form)
            let cur_readers = *readers.get(&cur).unwrap_or(&0);
            if cur_readers != 1 && !links.is_empty() {
                break;
            }
            if links.is_empty() && cur_readers == 0 {
                break; // a head nothing reads can never reach an out
            }
            // scan Lets in statement order: direct add, then the split,
            // then the mul-terminal — first match wins
            let mut nxt: Option<(u32, u64, u64, Option<u32>)> = None;
            for s2 in p.stmts.iter() {
                if let Stmt::Let { dst, val } = s2 {
                    if *dst == cur || visited.contains_key(dst) {
                        continue;
                    }
                    // (1) the fused constant add: val = cur + c
                    if let Some((r, c)) = add_const_over_arg(val, cur) {
                        nxt = Some((*dst, r, c, None));
                        break;
                    }
                    // (2)/(3) the Mul forms: val = cur·R
                    if let Node::Mul { kids } = val {
                        let (x, y) = (&kids.0, &kids.1);
                        let r = if is_arg(x, cur) {
                            const_u64(y)
                        } else if is_arg(y, cur) {
                            const_u64(x)
                        } else {
                            None
                        };
                        if let Some(r) = r {
                            let t = *dst;
                            let t_readers = *readers.get(&t).unwrap_or(&0);
                            // (2) the split: t single-reader AND a LATER
                            // Let u reads t with + c — the fused link
                            // cur → u = cur·R + c, t dies in the fold
                            if t_readers == 1 {
                                let t_i = *let_idx.get(&t).unwrap_or(&usize::MAX);
                                let mut split: Option<(u32, u64)> = None;
                                for s3 in p.stmts.iter().skip(t_i + 1) {
                                    if let Stmt::Let { dst: u_dst, val: u_val } = s3 {
                                        if let Some((_r1, c)) = add_const_over_arg(u_val, t) {
                                            split = Some((*u_dst, c));
                                            break;
                                        }
                                    }
                                }
                                if let Some((u_dst, c)) = split {
                                    if !visited.contains_key(&u_dst) {
                                        nxt = Some((u_dst, r, c, Some(t)));
                                        break;
                                    }
                                }
                            }
                            // (3) the mul-terminal: no addend Let took it —
                            // the link is cur → t = cur·R (c = 0); t stays
                            // the visible target (its consumers — however
                            // many — read the closed form after the fold)
                            if !visited.contains_key(&t) {
                                nxt = Some((t, r, 0, None));
                                break;
                            }
                        }
                    }
                }
            }
            match nxt {
                Some((slot, r, c, internal)) => {
                    links.push((slot, r, c));
                    if let Some(t) = internal {
                        internals.push(t);
                        visited.insert(t, ());
                    }
                    visited.insert(slot, ());
                    cur = slot;
                }
                None => break,
            }
        }
        if links.len() >= 4 {
            let better = links.len() > best.as_ref().map(|(_, _, l, _)| l.len()).unwrap_or(0);
            if better {
                best = Some((head, head_val, links, internals));
            }
        }
    }
    best
}

/// Add(Arg(slot), Const(c)) or Add(Const(c), Arg(slot)) → Some((1, c))
fn add_const_over_arg(n: &Node, slot: u32) -> Option<(u64, u64)> {
    if let Node::Add { kids } = n {
        let (a, b) = (&kids.0, &kids.1);
        if is_arg(a, slot) {
            if let Some(c) = const_u64(b) {
                return Some((1, c));
            }
        }
        if is_arg(b, slot) {
            if let Some(c) = const_u64(a) {
                return Some((1, c));
            }
        }
    }
    None
}

fn is_arg(n: &Node, slot: u32) -> bool {
    matches!(n, Node::Arg { idx } if *idx == slot)
}

fn is_load_slot_node(n: &Node) -> bool {
    matches!(n, Node::Arg { idx } if *idx & 0x8000_0000 != 0 && *idx != IND)
}

/// CLOSE driver: find the chain, build the closed term, fold, keep the
/// consumers whole.
///
/// The closed term — the chain a₁ = head; a_{k+1} = a_k·R_k + c_k is
/// AFFINE in head:
///   a_N = head·(Π R_k) + K,   K = the same chain simulated from head = 0
/// Both host-side quantities wrap in the same ring, in the same order
/// the chain performs — exact by construction; the dual differential
/// gate (interp + circuit battery) is the proof.
pub fn close(p: &Pipeline, _spec: &RegionSpec) -> Option<(Pipeline, &'static str)> {
    let (head, head_val, links, internals) = chain_of(p)?;
    let _ = head;
    let last = links.last()?.0;
    let all_add = links.iter().all(|&(_, r, _)| r == 1);
    let closed = if all_add {
        // SHAPE 1 (v2.33 bit-compat): head + Σc — one add
        let mut sum_c = 0u64;
        for &(_, _, c) in links.iter() {
            sum_c = sum_c.wrapping_add(c);
        }
        if sum_c == 0 {
            head_val.clone()
        } else {
            t_add(head_val.clone(), t_const(sum_c as i64))
        }
    } else {
        // SHAPE 2 (v2.34): head·(ΠR) + K — one mul + one add
        let mut rn: u64 = 1;
        for &(_, r, _) in links.iter() {
            rn = rn.wrapping_mul(r);
        }
        let mut k: u64 = 0;
        for &(_, r, c) in links.iter() {
            k = k.wrapping_mul(r).wrapping_add(c);
        }
        t_add(t_mul(head_val.clone(), t_const(rn as i64)), t_const(k as i64))
    };
    // fold: delete the interior links' Lets (all but `last`) plus every
    // split intermediate; rewrite `last`'s Let to the closed term.
    // `head`'s Let stays as-is (v2.33 discipline — its value is embedded
    // in the closed term, its slot dies with the interior links).
    let mut fold_slots: FxMap<u32, ()> = fx_map(16);
    for &(s, _, _) in links.iter() {
        if s != last {
            fold_slots.insert(s, ());
        }
    }
    for &t in internals.iter() {
        fold_slots.insert(t, ());
    }
    let mut q = p.clone();
    let mut stmts = Vec::with_capacity(q.stmts.len());
    for s in q.stmts.iter() {
        match s {
            Stmt::Let { dst, .. } if *dst == last => {
                stmts.push(Stmt::Let { dst: last, val: closed.clone() });
            }
            Stmt::Let { dst, .. } if fold_slots.contains_key(dst) => {
                continue; // interior link or split intermediate — folded away
            }
            other => stmts.push(other.clone()),
        }
    }
    q.stmts = stmts;
    Some((q, "close"))
}

/* ================================================================== */
/* PACK — SWAR representation (N one-bit elements → one byte word)     */
/* ================================================================== */

/// PACK: a FilterSum pipeline over ONE-BIT elements whose buffer holds
/// ≤ 8 elements re-represents as a SINGLE packed byte element: every
/// Store(bit i) → one shift-or into the packed word; the Filter
/// cond-mask multiplies the PACKED word once (branchless); the Sum is
/// popcount-of-masked-word … expressed as chained adds of extracted
/// bits (the basis has no popcount atom — the adds ARE the popcount).
/// In the term plane: packed = Σ_i bit_i·2^i (shift-or), masked =
/// packed & mask, sum = Σ_i (masked >> i) & 1 … all closed 22-op terms.
///
/// The REWRITE (pipeline level):
///   bit stores (b_0..b_7 into buf 0)  →  ONE packed Let + ONE Store
///   filters per element               →  ONE Filter on the packed word
///   the Σ over elements               →  the extracted-bit add chain
pub fn pack(p: &Pipeline, spec: &RegionSpec) -> Option<(Pipeline, &'static str)> {
    // preconditions: one-bit elements, a single buffer, ≤ 8 elements,
    // every element stored, the class is FilterSum (or a bare sum)
    if p.elem_bits != 1 {
        return None;
    }
    let bufs: std::collections::HashSet<u32> =
        spec.stores.iter().map(|&(b, _)| b).collect();
    if bufs.len() != 1 {
        return None;
    }
    let _buf = *bufs.iter().next()?;
    let mut elems: Vec<u32> = spec.stores.iter().map(|&(_, i)| i).collect();
    elems.sort_unstable();
    elems.dedup();
    if elems.is_empty() || elems.len() > 8 || elems.last()? != &(elems.len() as u32 - 1) {
        return None; // not the dense 0..n shape
    }
    // collect: per element, the STORED VALUE TERM and the FILTER COND
    // (a Filter whose keep feeds the store — the build→filter spine)
    let mut val_of: FxMap<u32, Node> = fx_map(8);
    let mut cond_of: FxMap<u32, Node> = fx_map(8);
    for s in p.stmts.iter() {
        match s {
            Stmt::Store { idx, val, .. } => {
                val_of.insert(*idx, val.clone());
            }
            // the filter spine: Filter dst whose dst is later stored —
            // recognized below by walking stores' value terms
            _ => {}
        }
    }
    // filters: walk Lets/Filters in order; a Filter's dst used as a
    // store value (directly or through a chain) records its cond
    for s in p.stmts.iter() {
        if let Stmt::Filter { dst, cond, keep } = s {
            // does this dst reach a store (as the keep-chain's value)?
            for (&i, v) in val_of.iter() {
                if term_refs_slot(v, *dst) {
                    cond_of.insert(i, cond.clone());
                    let _ = keep;
                }
            }
        }
    }
    // the packed word: Σ val_i << i (only stored, non-filtered values)
    let mut packed: Option<Node> = None;
    for &i in elems.iter() {
        let v = val_of.get(&i)?;
        let piece = if i == 0 { v.clone() } else { t_shl(v.clone(), i) };
        packed = Some(match packed {
            None => piece,
            Some(acc) => t_bin("or", acc, piece), // disjoint bits — or ≡ add
        });
    }
    let packed = packed?;
    // the filter mask: Σ cond_i << i, applied ONCE to the packed word
    let mut mask: Option<Node> = None;
    let mut any_cond = false;
    for &i in elems.iter() {
        match cond_of.get(&i) {
            Some(c) => {
                any_cond = true;
                let piece = if i == 0 { c.clone() } else { t_shl(c.clone(), i) };
                mask = Some(match mask {
                    None => piece,
                    Some(acc) => t_bin("or", acc, piece),
                });
            }
            None => {
                // an UNFILTERED element contributes an always-keep mask bit
                mask = Some(match mask {
                    None => t_shl(t_const(1), i),
                    Some(acc) => t_bin("or", acc, t_shl(t_const(1), i)),
                });
            }
        }
    }
    let mask = mask;
    // the packed + masked value
    let masked = if any_cond {
        t_bin("and", packed.clone(), mask.clone()?)
    } else {
        packed.clone()
    };
    // the sum: the add chain over extracted bits (word >> i) & 1 —
    // one LShr+And per element, chained Adds (the term-plane popcount)
    let sum = sum_over(&masked, &elems);
    // build the packed pipeline: ONE Let (packed) + ONE optional Let
    // (masked) + ONE Let per out (the add chain) — ZERO stores
    let mut q = Pipeline {
        name: format!("{}·packed", p.name),
        n_args: p.n_args,
        elem_bits: p.elem_bits,
        stmts: Vec::new(),
        outs: p.outs.clone(),
    };
    let packed_slot = 0x2000_0000;
    q.stmts.push(Stmt::Let { dst: packed_slot, val: packed.clone() });
    let masked_slot = 0x2000_0001;
    // the sum chain runs over the masked word: bind it once, then the
    // out slot takes the add chain over its extracted bits
    let sum_base = if any_cond {
        q.stmts.push(Stmt::Let {
            dst: masked_slot,
            val: t_bin("and", t_arg(packed_slot), mask.clone()?),
        });
        t_arg(masked_slot)
    } else {
        t_arg(packed_slot)
    };
    // the out slots: the pipeline's outs were load slots (plane reads);
    // rebind them to the sum term (the add chain over the packed bits)
    let out_slot = p.outs.first().copied()?;
    q.stmts.push(Stmt::Let { dst: out_slot, val: sum_over(&sum_base, &elems) });
    let _ = sum;
    Some((q, "swar-pack"))
}

fn term_refs_slot(n: &Node, slot: u32) -> bool {
    if let Node::Arg { idx } = n {
        if *idx == slot {
            return true;
        }
    }
    n.kids().iter().any(|k| term_refs_slot(k, slot))
}

/// materialize the pure term of one OUT slot: inline the pipeline's Let
/// chain (a small, line-one-style substitution) until only the input
/// args remain. Refuses (None) when the slot still depends on a plane
/// LOAD (an escaped element — not pure, not feedable to the tiers).
pub fn out_term_of(p: &Pipeline, slot: u32) -> Option<Node> {
    // the binding table: dst → term (latest wins, program order)
    let mut binds: FxMap<u32, Node> = fx_map(16);
    for s in p.stmts.iter() {
        match s {
            Stmt::Let { dst, val } => {
                binds.insert(*dst, val.clone());
            }
            Stmt::Filter { dst, cond, keep } => {
                binds.insert(*dst, t_sel(cond.clone(), keep.clone(), t_const(0)));
            }
            _ => {}
        }
    }
    // inline to a fixpoint (the Let chains are finite and shallow; the
    // 32-deep cap refuses pathological cycles loudly)
    let mut t = binds.get(&slot)?.clone();
    for _ in 0..32 {
        let before = format!("{:?}", t);
        inline_binds(&mut t, &binds);
        if format!("{:?}", t) == before {
            break;
        }
    }
    // refuse plane loads (an escaped dependency)
    if refs_load(&t) {
        return None;
    }
    Some(t)
}

fn inline_binds(n: &mut Node, binds: &FxMap<u32, Node>) {
    if let Node::Arg { idx } = n {
        if let Some(t) = binds.get(idx) {
            *n = t.clone();
            return;
        }
    }
    let kids: Vec<Node> = n.kids().into_iter().cloned().collect();
    if kids.is_empty() {
        return;
    }
    let mut new_kids = kids;
    for k in new_kids.iter_mut() {
        inline_binds(k, binds);
    }
    *n = rebuild(n.clone(), &new_kids);
}

fn refs_load(n: &Node) -> bool {
    if let Node::Arg { idx } = n {
        if is_load_slot(*idx).is_some() {
            return true;
        }
    }
    n.kids().iter().any(|k| refs_load(k))
}

/// a few witness tuples + outputs for one OUT slot (the honest witness:
/// real interp values, not a hand-wave)
pub fn witness_tuples(p: &Pipeline, slot: u32, count: u32) -> Vec<(Vec<u64>, u64)> {
    let mut rng = SplitMix64(0x51EE_0031_C0DE_0000 | (slot as u64) << 32);
    let n = p.n_args.max(1) as usize;
    let mut out = Vec::new();
    for k in 0..count {
        let args: Vec<u64> = if k == 0 {
            vec![0u64; n]
        } else {
            (0..n).map(|_| rng.next()).collect()
        };
        if let Some(st) = interp_pipeline(p, &args) {
            if let Some(&v) = st.binds.get(&slot) {
                out.push((args, v));
            }
        }
    }
    out
}

/// the popcount-style add chain over a packed word's low `elems.len()`
/// bits: Σ_i (word >> i) & 1 — the term-plane SWAR reduction
fn sum_over(word: &Node, elems: &[u32]) -> Node {
    let mut sum: Option<Node> = None;
    for &i in elems.iter() {
        let bit = t_bin("and", t_bin("lshr", word.clone(), t_const(i as i64)), t_const(1));
        sum = Some(match sum {
            None => bit,
            Some(acc) => t_add(acc, bit),
        });
    }
    sum.expect("nonempty elems")
}

/* ================================================================== */
/* SWITCH — bounded-key table → direct-mapped plane                    */
/* ================================================================== */

/// SWITCH: a BoundedKeyTable pipeline (stores keyed by masked args)
/// whose key space is provably small re-represents as a DENSE element
/// plane: the mask IS the direct-map. In the pipeline plane the buffers
/// are already logical (buf, idx) — the switch fires when the STORE
/// INDICES are non-trivial terms (computed keys): it rewrites them to
/// the masked key directly and hoists the mask out of every key term
/// (one And instead of per-access masking). This round recognizes the
/// shape (idx terms of the form key & K) and rewrites the per-store
/// masking into a single shared Let when the same K repeats — the
/// direct-mapped representation with the mask computed ONCE.
/* ================================================================== */
/* GENESIS — the circuit-plane axiom proof, mapped back to the IR      */
/* (v2.32: the genesis universal synthesizer's memory axioms join the  */
/*  strategy ladder — the McCarthy passes + Wake-Sleep crystallization */
/*  run on the LOWERED circuit; when they prove stores dead the       */
/*  proof is projected back to statement deletion)                     */
/* ================================================================== */

/// Strategy 5 — GENESIS. The circuit plane sees memory traffic the
/// statement plane cannot express (epoch chains, byte-granule aliasing),
/// and the McCarthy axioms (dead-store elision, redundant-store
/// elision, read-over-write forwarding) prove stores removable WITH
/// wire-equality evidence — a stronger proof than the syntactic escape
/// rule FUSE uses. The proof projects back: if the axiom pass deleted
/// the store for element (buf,idx) and the lowered circuit is battery-
/// equivalent, the corresponding STATEMENTS are deleted and consumers
/// re-plumbed through the def-use table exactly like FUSE does.
///
/// Honest no-op refusal: fires only when the circuit pass deleted ≥1
/// store AND the projected pipeline differs from the incumbent.
pub fn genesis(p: &Pipeline, _spec: &RegionSpec) -> Option<(Pipeline, &'static str)> {
    // lower the incumbent — the circuit IS the verification substrate
    let (mut c, _) = lower_pipeline(p)?;
    let stores_before = count_stores(&c) as u32;
    // the axiom battery: dead-store elision, redundant-store elision,
    // read-over-write forwarding (fixpoint). Run BEFORE any DCE — the
    // surviving stores' address wires still point at the canonical
    // const atoms at their pre-pass arena positions, so the
    // (buf,idx) decode below reads stable indices (crystallization's
    // DCE compacts the arena and would invalidate them — the v2.32
    // probe caught exactly that).
    let axiom_fires = crate::genesis::memory_axiom_pass(&mut c);
    let stores_after = count_stores(&c) as u32;
    if stores_after == stores_before {
        // nothing was PROVEN dead on the circuit plane — refuse rather
        // than claim a no-op win
        return None;
    }
    // WHICH elements survived (decoded from stable, pre-DCE addresses)
    let surviving = surviving_elements(&c, p.elem_bits);
    // the shrinkage pass runs AFTER the decode (pure-ALU collapse +
    // root-reachability DCE — it shrinks atoms but deletes no stores;
    // its ledger joins the caller's stats)
    let cryst = crate::genesis::crystallize_abstractions(&mut c, 2);
    // v2.33 — the byte-store consistency check, width-aware: a surviving
    // element owns ceil(width/8) byte stores in the wide modes (1 in the
    // ≤8-bit mode); the decode is sound iff the surviving byte-store
    // count equals stores_after exactly (a partial byte set means a
    // shape we do not understand — computed addresses, exotic layouts —
    // and the projection refuses loudly, never guesses)
    let bytes_per_elem = if p.elem_bits <= 8 { 1 } else { (p.elem_bits as u32 + 7) / 8 };
    if surviving.len() as u32 * bytes_per_elem != stores_after {
        // the decode disagreed with the store count — a shape we do not
        // understand (computed addresses) — refuse loudly, never guess
        return None;
    }
    // the statement projection. STATEMENT-LEVEL (the v2.32 lesson): the
    // surviving set is per ELEMENT, but the pipeline may store an
    // element SEVERAL times (the dead-overwrite shape) — the axiom
    // deleted the earlier stores, and the survivor is the LAST one.
    // The projection keeps, for each surviving element, its final
    // Store statement and deletes the earlier ones; no rebind is
    // needed (plane reads resolve through the surviving store).
    // Elements with NO surviving store died entirely — their plane
    // reads rebind to the deleted producer (the FUSE discipline).
    // LAST-WRITE-WINS is exactly the sequential plane semantics the
    // axiom proved, so the projection cannot change any observable.
    let mut last_store: FxMap<(u32, u32), usize> = fx_map(8);
    for (i, s) in p.stmts.iter().enumerate() {
        if let Stmt::Store { buf, idx, .. } = s {
            last_store.insert((*buf, *idx), i);
        }
    }
    let mut q = p.clone();
    let mut rebinds: FxMap<u32, Node> = fx_map(8);
    let mut stmts = Vec::with_capacity(q.stmts.len());
    for (i, s) in p.stmts.iter().enumerate() {
        match s {
            Stmt::Store { buf, idx, val } => {
                let elem = (*buf, *idx);
                if surviving.contains(&elem) {
                    if last_store.get(&elem) == Some(&i) {
                        stmts.push(s.clone()); // THE surviving write (the last one)
                    }
                    // an earlier store of a surviving element: the axiom
                    // proved it dead (overwritten, no load between) — drop
                } else {
                    // the element died entirely — rebind its plane reads
                    rebinds.insert(load_slot(*buf, *idx), val.clone());
                    // (a later store of the same dead element overwrites
                    // the rebind — last write wins, same as the plane)
                }
            }
            _ => stmts.push(s.clone()),
        }
    }
    // an element with a SURVIVING store keeps its plane reads — remove
    // any rebind for it (the last surviving store is the plane's truth).
    // DETERMINISM: iterate the STATEMENTS (in order), never the HashSet
    // (std's RandomState is per-process random — the v2.32 determinism
    // gate caught exactly that flake on its first run).
    for s in p.stmts.iter() {
        if let Stmt::Store { buf, idx, .. } = s {
            if surviving.contains(&(*buf, *idx)) {
                rebinds.remove(&load_slot(*buf, *idx));
            }
        }
    }
    q.stmts = stmts;
    for s in q.stmts.iter_mut() {
        rewrite_stmt_terms(s, &rebinds);
    }
    // outs that were loads of now-dead elements resolve through the
    // rebind table (the same Let discipline FUSE uses)
    for &o in p.outs.iter() {
        if let Some((buf, idx)) = is_load_slot(o) {
            if let Some(prod) = rebinds.get(&load_slot(buf, idx)) {
                q.stmts.push(Stmt::Let { dst: o, val: prod.clone() });
            }
        }
    }
    // compare structurally via the debug text (Stmt carries Rc kids; a
    // PartialEq derive would add a bound to Node for one call site)
    if format!("{:?}", q.stmts) == format!("{:?}", p.stmts) {
        return None; // projection was a no-op — nothing honest to claim
    }
    let _ = (axiom_fires, cryst); // the ledger (surfaced by the caller's stats)
    if std::env::var("SOUL_LIFT_TRACE").is_ok() {
        eprintln!(
            "[lift-genesis] accepted: axiom_fires={} cryst={} surviving={:?} stores {}→{}",
            axiom_fires,
            cryst,
            surviving,
            stores_before,
            stores_after
        );
    }
    Some((q, "genesis"))
}

/// decode the (buf, idx) a surviving MemStore writes, from its address
/// wires: element_addr emits [1, buf&1, idx>>1&1, idx&1] — the four
/// const atoms ARE the encoding, and ConstOne/ConstZero are literal.
fn surviving_elements(c: &Circuit, width: u32) -> std::collections::HashSet<(u32, u32)> {
    let mut out = std::collections::HashSet::new();
    for a in c.arena.iter() {
        if let Atom::MemStore { addr, .. } = a {
            let mut bits = [0u32; 4];
            let mut ok = true;
            for (k, &w) in addr.iter().enumerate() {
                match c.arena.get(w as usize) {
                    Some(Atom::ConstOne) => bits[k] = 1,
                    Some(Atom::ConstZero) | None => bits[k] = 0,
                    _ => {
                        ok = false; // a computed address — not one of ours
                        break;
                    }
                }
            }
            if !ok || bits[0] != 1 {
                continue;
            }
            // the width mode's slot → element decode (element_addr's
            // inverse — v2.33: each mode spends the three address bits
            // its own way)
            let (buf, slot) = (bits[1], (bits[2] << 1) | bits[3]);
            let elem = if width <= 8 {
                // narrow: b1 = buf, slot = idx
                if slot > 3 {
                    continue;
                }
                slot
            } else if width <= 16 {
                // b1 = buf, slot = idx·2 + byte → element = slot/2
                if slot > 3 {
                    continue;
                }
                slot / 2
            } else {
                // 32/64-bit: b1..b3 = byte bits, ONE element (buf 0)
                if buf != 0 {
                    continue;
                }
                0
            };
            out.insert((buf, elem));
        }
    }
    out
}

/// switch doc placeholder — keeps the section below intact
pub fn switch(p: &Pipeline, spec: &RegionSpec) -> Option<(Pipeline, &'static str)> {
    if spec.class != Class::BoundedKeyTable || spec.stores.len() < 2 {
        return None;
    }
    // collect the masks AND key terms of store VALUE terms (the
    // bounded-key shape: val = key & K with the SAME key and the SAME
    // K across stores — the direct-map precondition: one shared index)
    let mut masks: Vec<u64> = Vec::new();
    let mut key_terms: Vec<Node> = Vec::new();
    for s in p.stmts.iter() {
        if let Stmt::Store { val, .. } = s {
            if let Node::And { kids } = val {
                if let Some(k) = const_u64(&kids.1) {
                    masks.push(k);
                    key_terms.push(kids.0.clone());
                }
            }
        }
    }
    if masks.len() < 2 {
        return None;
    }
    let k0 = masks[0];
    if k0 == 0 || k0 == u64::MAX || !masks.iter().all(|&m| m == k0) {
        return None; // not a repeated bounded mask — refuse
    }
    // SOUNDNESS: every store must share the SAME key term (structural
    // equality) — otherwise hoisting one shared Let would change which
    // key each store maps. The differential gate double-checks, but the
    // rewrite refuses by construction here.
    if !key_terms.iter().all(|t| *t == key_terms[0]) {
        return None;
    }
    // the shared-mask rewrite: ONE Let(masked_key = key & K); every
    // store reads the shared Let (the mask computed ONCE — the CSE of
    // representation switching)
    let mut q = p.clone();
    q.name = format!("{}·switched", p.name);
    let shared_slot = 0x3000_0000;
    for s in q.stmts.iter_mut() {
        if let Stmt::Store { val, .. } = s {
            if let Node::And { kids } = val {
                if const_u64(&kids.1) == Some(k0) {
                    *val = t_arg(shared_slot);
                }
            }
        }
    }
    q.stmts.insert(
        0,
        Stmt::Let { dst: shared_slot, val: t_bin("and", key_terms[0].clone(), t_const(k0 as i64)) },
    );
    Some((q, "bounded-table"))
}

/* ================================================================== */
/* Layer 4 — the gates and the composition                             */
/* ================================================================== */

/// GATE 1 — the interpreter differential (semantic, layout-free):
/// original vs candidate on corners + fuzz tuples; observables (outs +
/// trace) must agree wherever the ORIGINAL is defined.
pub fn differential_gate(orig: &Pipeline, cand: &Pipeline, rng: &mut SplitMix64) -> (bool, u32) {
    let n = orig.n_args.max(1) as usize;
    let mut tuples: Vec<Vec<u64>> = vec![vec![0u64; n], vec![u64::MAX; n]];
    for i in 0..n {
        for v in [1u64, 0xFF, 0xFFFF, 0x8000_0000_0000_0000] {
            let mut t = vec![0u64; n];
            t[i] = v;
            tuples.push(t);
        }
    }
    for _ in 0..96 {
        tuples.push((0..n).map(|_| rng.next()).collect());
    }
    let mut checked = 0u32;
    for t in tuples.iter() {
        let a = interp_observables(orig, t);
        let b = interp_observables(cand, t);
        checked += 1;
        match (a, b) {
            (Some(a), Some(b)) => {
                if a != b {
                    return (false, checked);
                }
            }
            (None, None) => {}
            (Some(_), None) => return (false, checked), // cand poison where orig defined
            (None, Some(_)) => {} // extra definedness is unobservable
        }
    }
    (true, checked)
}

/// GATE 2 — the circuit battery (layout-faithful): lower BOTH sides to
/// genesis circuits; the (Regs, Trace) planes must match on corners +
/// fuzz (the genesis TransitionSpec discipline, applied to observables
/// — the memory planes of two DIFFERENT representations are compared
/// through the interp gate, which is exactly why both gates exist).
pub fn circuit_gate(orig: &Pipeline, cand: &Pipeline, rng: &mut SplitMix64) -> (bool, u32) {
    let (oc, _) = match lower_pipeline(orig) {
        Some(x) => x,
        None => return (false, 0), // orig not lowerable — the gate is vacuous-fail
    };
    let (cc, _) = match lower_pipeline(cand) {
        Some(x) => x,
        None => return (true, 0), // cand lives only at IR level (e.g. symbolic) — the interp gate owns it
    };
    let n = orig.n_args.max(1) as usize;
    let mut tuples: Vec<Vec<u64>> = vec![vec![0u64; n], vec![u64::MAX; n]];
    for _ in 0..64 {
        tuples.push((0..n).map(|_| rng.next()).collect());
    }
    let mut checked = 0u32;
    for t in tuples.iter() {
        let a = eval_circuit(&oc, t);
        let b = eval_circuit(&cc, t);
        checked += 1;
        if let (Some(a), Some(b)) = (&a, &b) {
            // traces: exact order + payload
            if a.trace != b.trace {
                return (false, checked);
            }
            // regs: pack and compare (both sides lower with the same
            // elem width, so the packing is comparable)
            let ra = pack_regs(&a, &oc);
            let rb = pack_regs(&b, &cc);
            if ra != rb {
                return (false, checked);
            }
        } else if a.is_some() != b.is_some() {
            return (false, checked);
        }
    }
    (true, checked)
}

/// pack a circuit's regs_out into words (the low bits of each word)
fn pack_regs(st: &crate::genesis::UniversalState, c: &Circuit) -> Vec<u64> {
    let width = c.width.min(64) as usize;
    c.regs_out
        .chunks(width.max(1))
        .map(|chunk| {
            let mut v = 0u64;
            for (k, &w) in chunk.iter().enumerate() {
                if let Some(b) = st.w[w as usize] {
                    v |= (b & 1) << k;
                }
            }
            v
        })
        .collect()
}

/// the per-pipeline result the engine's stats plane reports
#[derive(Clone, Debug)]
pub struct PipelineResult {
    pub name: String,
    /// which strategies FIRED (in order — the proof chain)
    pub fired: Vec<&'static str>,
    /// the winning pipeline (possibly the original)
    pub best: Pipeline,
    /// the ledger before/after
    pub before: Ledger,
    pub after: Ledger,
    /// gates: interp tuples checked, circuit tuples checked, all passed
    pub interp_checks: u32,
    pub circuit_checks: u32,
    pub verified: bool,
    /// why each strategy declined (the honest skip ledger)
    pub declined: Vec<&'static str>,
}

/// THE COMPOSITION DRIVER — carve, extract, synthesize, verify. Every
/// strategy runs in the directive's order (FUSE → CLOSE → PACK →
/// SWITCH); each candidate must pass BOTH gates (its own incremental
/// proof) before it becomes the incumbent for the next strategy (the
/// incremental composition — a later strategy sees only verified
/// state); the final product is re-verified against the ORIGINAL so a
/// chain of individually-correct rewrites cannot drift.
/// one strategy attempt: gate the candidate against the incumbent,
/// promote on double-proof. A free function (not a closure) so `rng`
/// moves through it cleanly.
fn try_strategy(
    pipe: &Pipeline,
    name: &'static str,
    cand: Option<(Pipeline, &'static str)>,
    rng: &mut SplitMix64,
    cur: &mut Pipeline,
    fired: &mut Vec<&'static str>,
    declined: &mut Vec<&'static str>,
    ic: &mut u32,
    cc: &mut u32,
) -> bool {
    let (q, tag) = match cand {
        Some(x) => x,
        None => {
            declined.push(name);
            return false;
        }
    };
    // the INCREMENTAL gate: candidate vs the CURRENT incumbent
    let (ok1, n1) = differential_gate(pipe, &q, rng);
    *ic += n1;
    if !ok1 {
        declined.push(name);
        return false;
    }
    let (ok2, n2) = circuit_gate(pipe, &q, rng);
    *cc += n2;
    if !ok2 {
        declined.push(name);
        return false;
    }
    *cur = q;
    fired.push(tag);
    true
}

pub fn run_pipelines(pipelines: &[Pipeline], budget_ms: u32) -> Vec<PipelineResult> {
    let mut rng = SplitMix64(0x1E5E_E31A_B1E5_5117);
    let mut out = Vec::with_capacity(pipelines.len());
    let t0 = crate::wasmtime::Instant::now();
    for p in pipelines.iter() {
        if t0.elapsed().as_millis() as u32 > budget_ms {
            break; // the shared budget — the lift plane never starves the tiers
        }
        let spec = extract_spec(p, &mut rng);
        let before = match lower_pipeline(p) {
            Some((c, s)) => Ledger {
                atoms: c.arena.len() as u32,
                stores: s,
                cycles: dynamic_cycles(&c),
                mdl_bits: compressed_bits(&c),
            },
            None => Ledger::default(),
        };
        let mut cur = p.clone();
        let mut fired: Vec<&'static str> = Vec::new();
        let mut declined: Vec<&'static str> = Vec::new();
        let mut interp_checks = 0u32;
        let mut circuit_checks = 0u32;

        // the strategy ladder — each step verified before the next
        let p0 = cur.clone();
        let f0 = fuse(&p0, &spec);
        try_strategy(&p0, "fuse", f0.map(|q| (q, "fuse")), &mut rng, &mut cur, &mut fired, &mut declined, &mut interp_checks, &mut circuit_checks);

        let p1 = cur.clone();
        let spec1 = extract_spec(&p1, &mut rng);
        let c1 = close(&p1, &spec1);
        try_strategy(&p1, "close", c1, &mut rng, &mut cur, &mut fired, &mut declined, &mut interp_checks, &mut circuit_checks);

        let p2 = cur.clone();
        let spec2 = extract_spec(&p2, &mut rng);
        let pk = pack(&p2, &spec2);
        try_strategy(&p2, "pack", pk, &mut rng, &mut cur, &mut fired, &mut declined, &mut interp_checks, &mut circuit_checks);

        let p3 = cur.clone();
        let spec3 = extract_spec(&p3, &mut rng);
        let sw = switch(&p3, &spec3);
        try_strategy(&p3, "switch", sw, &mut rng, &mut cur, &mut fired, &mut declined, &mut interp_checks, &mut circuit_checks);

        // v2.32 — Strategy 5: the genesis circuit-plane proof (McCarthy
        // memory axioms + crystallization on the LOWERED circuit, the
        // survivors projected back to statement deletion). Runs LAST:
        // it sees the post-deforestation shape, where the remaining
        // stores are exactly the ones needing circuit-grade evidence.
        let p4 = cur.clone();
        let spec4 = extract_spec(&p4, &mut rng);
        let ge = genesis(&p4, &spec4);
        try_strategy(&p4, "genesis", ge, &mut rng, &mut cur, &mut fired, &mut declined, &mut interp_checks, &mut circuit_checks);

        // the FINAL whole-composition proof: best vs the ORIGINAL
        let (ok_final, n_final) = differential_gate(p, &cur, &mut rng);
        interp_checks += n_final;
        let (ok_circ, n_circ) = circuit_gate(p, &cur, &mut rng);
        circuit_checks += n_circ;
        let verified = ok_final && ok_circ;

        let after = match lower_pipeline(&cur) {
            Some((c, s)) => Ledger {
                atoms: c.arena.len() as u32,
                stores: s,
                cycles: dynamic_cycles(&c),
                mdl_bits: compressed_bits(&c),
            },
            None => Ledger::default(),
        };
        if !verified {
            // a failed final proof REVERTS to the original — never ship
            // an unverified chain (the honest discipline)
            cur = p.clone();
        }
        out.push(PipelineResult {
            name: p.name.clone(),
            fired,
            best: cur,
            before,
            after,
            interp_checks,
            circuit_checks,
            verified,
            declined,
        });
    }
    out
}
