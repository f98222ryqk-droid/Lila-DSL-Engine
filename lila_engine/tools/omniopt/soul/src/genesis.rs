//! v2.30 — GENESIS: the universal state-transition synthesis plane.
//!
//! THE THESIS (the v2.30 directive): every program, function, basic
//! block, or whole binary is a single state-transition function over a
//! flat byte array —
//!
//!   (Regs_in, Mem_in, Trace_in) --δ--> (Regs_out, Mem_out, Trace_out)
//!
//! There are no "structs", "pointers", "strings", or "objects" — only
//! ReadByte(Mem, Addr) and WriteByte(Mem, Addr, Byte), bitvectors in
//! Regs, and an append-only Trace of observable external events. The
//! synthesizer therefore needs ZERO domain knowledge: it treats every
//! region of code identically as a state transition to compress, and
//! accepts a candidate iff (Trace, Mem, Regs) all match the original
//! while the MDL-weighted cost strictly drops.
//!
//! THE IRREDUCIBLE PRIMITIVE BASIS (everything else is invented):
//!   1. Bits & logic: ConstZero, ConstOne, And, Xor   (functionally
//!      complete — adders, multipliers, IEEE-754 are all AND/XOR
//!      networks)
//!   2. State: MemLoad / MemStore over one flat byte space
//!   3. Branch: If(bit, w_true, w_false) — every CFG is a Select DAG
//!   4. External: Emit(tag, payload) — the ONLY pinned invariant
//!   5. InventedOp — self-minted vocabulary (Wake-Sleep)
//!
//! By refusing to bake in "AoS→SoA" or "PrefixScan" as primitives, the
//! search stays free to invent structures that have no name in
//! computer science — they are all just patterns of Load/Store and
//! AND/XOR.
//!
//! MDL SELF-BOOTSTRAPPING (the anti-explosion answer): fitness is
//!
//!   Score(P) = (counterexamples_failed, ExecutionCycles + λ·CompressedBits)
//!
//! — correctness dominates, then cycles, then description length.
//! Compression pressure forces the search to find ALGORITHMS rather
//! than memorize outputs. CEGIS grows the candidate solely to satisfy
//! the counterexamples the oracle has actually produced; Wake-Sleep
//! crystallization mints repeated sub-circuits as new vocabulary.
//!
//! This module is deliberately SELF-CONTAINED and ADDITIVE: the frozen
//! v2.29 contract (job JSON, oracle_checks=3,825,780, the summary
//! line's engine numbers) is untouched. Genesis runs from `soul
//! genesis` and its own selftest section (the `v2.30:` segment).
//!
//! WIRE CONVENTION: a wire id IS an arena index. The first
//! n_args·width atoms are InputBit slots (wires 0..N); every emitted
//! atom takes the next index. Removals renumber the whole circuit
//! (remap every reference) — ids never dangle.

use crate::fxhash::{fx_map, FxBuild, FxMap, FxSet};
use std::rc::Rc;

pub type WireId = u32;

/* ------------------------------------------------------------------ */
/* the primitive basis                                                 */
/* ------------------------------------------------------------------ */

/// The ONLY primitives in the universe. Everything else is invented by
/// the engine (InventedOp) or emerges as patterns of these.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Atom {
    ConstZero,
    ConstOne,
    /// input bit j of arg i (the bit-sliced argument plane)
    InputBit { arg: u32, bit: u32 },
    And(WireId, WireId),
    Xor(WireId, WireId),
    /// byte-granule load: value = Mem[addr] as a byte; `addr` is four
    /// wire slots packed (a0<<48)|(a1<<32)|(a2<<16)|a3
    MemLoad { mem: WireId, addr: [WireId; 4] },
    /// byte-granule store: writes Mem[addr] := val (8 bit-wires) and
    /// yields the new memory epoch (the address, as the epoch marker)
    MemStore { mem: WireId, addr: [WireId; 4], val: [WireId; 8] },
    /// every CFG construct reduces to this Select (poison on a
    /// non-boolean condition — the same discipline as the main oracle)
    If { c: WireId, t: WireId, f: WireId },
    /// observable external event — appended to the Trace (PINNED)
    Emit { tag: u32, payload: [WireId; 8] },
    /// a sub-circuit the engine itself minted (Wake-Sleep)
    InventedOp { op_id: u32, args: Vec<WireId> },
}

/// one synthesized "circuit": a flat arena of atoms. Wires 0..N are
/// the InputBit slots; roots live in (regs_out, trace, mem_root).
#[derive(Clone, Debug, Default)]
pub struct Circuit {
    pub n_args: u32,
    pub width: u32,
    /// (arg, bit) -> wire id (dense, the first arena atoms)
    pub inputs: FxMap<(u32, u32), WireId>,
    pub arena: Vec<Atom>,
    /// the final memory epoch wire; None ⇒ memory untouched
    pub mem_root: Option<WireId>,
    /// Emit output wires in program order — the pinned Trace
    pub trace: Vec<WireId>,
    /// the live-out register bit wires
    pub regs_out: Vec<WireId>,
    /// the engine's self-invented vocabulary
    pub library: Vec<InventedAbstraction>,
}

/// MDL + cycles fitness, lexicographic: correctness, then cycles,
/// then description length.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct GenesisFitness {
    pub counterexamples_failed: u32,
    pub dynamic_cycles: u64,
    pub compressed_code_bits: u64,
}

impl GenesisFitness {
    /// strictly worse than `other` on the lexicographic order
    pub fn worse_than(&self, other: &Self) -> bool {
        self.counterexamples_failed > other.counterexamples_failed
            || (self.counterexamples_failed == other.counterexamples_failed
                && (self.dynamic_cycles > other.dynamic_cycles
                    || (self.dynamic_cycles == other.dynamic_cycles
                        && self.compressed_code_bits > other.compressed_code_bits)))
    }
}

/// a self-invented subroutine minted when a sub-circuit recurs and
/// referencing it through the library pays for its own description.
#[derive(Clone, Debug)]
pub struct InventedAbstraction {
    pub op_id: u32,
    /// the body; its first `arity` arena atoms MUST be the InputBit
    /// slots in arg order (the positional binding contract)
    pub body: Circuit,
    pub arity: u32,
    /// MDL bits saved per the mint accounting
    pub compression_gain_bits: u64,
    pub uses: u32,
}

/* ------------------------------------------------------------------ */
/* construction                                                        */
/* ------------------------------------------------------------------ */

impl Circuit {
    /// the input plane: n args × width bits, wires 0..n·width
    pub fn with_inputs(n_args: u32, width: u32) -> Circuit {
        let mut c = Circuit::default();
        c.n_args = n_args;
        c.width = width;
        for a in 0..n_args {
            for b in 0..width {
                let wire = c.arena.len() as WireId;
                c.arena.push(Atom::InputBit { arg: a, bit: b });
                c.inputs.insert((a, b), wire);
            }
        }
        c
    }

    /// append an atom; its wire id is the new arena index
    pub fn emit(&mut self, atom: Atom) -> WireId {
        let id = self.arena.len() as WireId;
        self.arena.push(atom);
        id
    }

    /// remove the given arena indices and renumber EVERY wire
    /// reference (atoms, roots, trace, mem_root, inputs map) so ids
    /// stay dense. This is the primitive all elision passes share.
    pub fn remove_atoms(&mut self, dead: &FxSet<usize>) {
        if dead.is_empty() {
            return;
        }
        // remap[i] = new index of old index i (usize::MAX = dead)
        let n = self.arena.len();
        let mut remap = vec![usize::MAX; n];
        let mut next = 0usize;
        for i in 0..n {
            if dead.contains(&i) {
                continue;
            }
            remap[i] = next;
            next += 1;
        }
        let rw = |w: WireId| -> WireId {
            let r = remap[w as usize];
            assert!(r != usize::MAX, "dangling reference to a removed atom (wire {})", w);
            r as WireId
        };
        let kept: Vec<Atom> = (0..n)
            .filter(|i| !dead.contains(i))
            .map(|i| remap_atom(&self.arena[i], &rw))
            .collect();
        self.arena = kept;
        self.regs_out = self.regs_out.iter().map(|&w| rw(w)).collect();
        self.trace = self.trace.iter().map(|&w| rw(w)).collect();
        if let Some(m) = self.mem_root {
            self.mem_root = Some(rw(m));
        }
        let old_inputs: Vec<((u32, u32), WireId)> =
            self.inputs.iter().map(|(k, &v)| (*k, v)).collect();
        self.inputs.clear();
        for (k, w) in old_inputs {
            if remap[w as usize] != usize::MAX {
                self.inputs.insert(k, remap[w as usize] as WireId);
            }
        }
    }
}

/// re-point every reference to a forwarded wire (elided stores forward
/// their output to their `mem` input — the epoch chain must re-link
/// through the removal), then drop the dead atoms. `forward` chains are
/// chased to a fixed point.
fn splice_and_remove(c: &mut Circuit, dead: &FxSet<usize>, forward: &FxMap<WireId, WireId>) {
    if dead.is_empty() {
        return;
    }
    let resolve = |mut w: WireId| -> WireId {
        for _ in 0..64 {
            match forward.get(&w) {
                Some(&n) if n != w => w = n,
                _ => break,
            }
        }
        w
    };
    for i in 0..c.arena.len() {
        let a = remap_atom(&c.arena[i], &resolve);
        c.arena[i] = a;
    }
    c.regs_out = c.regs_out.iter().map(|&w| resolve(w)).collect();
    c.trace = c.trace.iter().map(|&w| resolve(w)).collect();
    if let Some(m) = c.mem_root {
        c.mem_root = Some(resolve(m));
    }
    c.remove_atoms(dead);
}

fn remap_atom(a: &Atom, rw: &impl Fn(WireId) -> WireId) -> Atom {
    match a {
        Atom::ConstZero => Atom::ConstZero,
        Atom::ConstOne => Atom::ConstOne,
        Atom::InputBit { arg, bit } => Atom::InputBit { arg: *arg, bit: *bit },
        Atom::And(x, y) => Atom::And(rw(*x), rw(*y)),
        Atom::Xor(x, y) => Atom::Xor(rw(*x), rw(*y)),
        Atom::If { c, t, f } => Atom::If { c: rw(*c), t: rw(*t), f: rw(*f) },
        Atom::MemLoad { mem, addr } => Atom::MemLoad {
            mem: rw(*mem),
            addr: [rw(addr[0]), rw(addr[1]), rw(addr[2]), rw(addr[3])],
        },
        Atom::MemStore { mem, addr, val } => Atom::MemStore {
            mem: rw(*mem),
            addr: [rw(addr[0]), rw(addr[1]), rw(addr[2]), rw(addr[3])],
            val: [
                rw(val[0]), rw(val[1]), rw(val[2]), rw(val[3]),
                rw(val[4]), rw(val[5]), rw(val[6]), rw(val[7]),
            ],
        },
        Atom::Emit { tag, payload } => Atom::Emit {
            tag: *tag,
            payload: [
                rw(payload[0]), rw(payload[1]), rw(payload[2]), rw(payload[3]),
                rw(payload[4]), rw(payload[5]), rw(payload[6]), rw(payload[7]),
            ],
        },
        Atom::InventedOp { op_id, args } => Atom::InventedOp {
            op_id: *op_id,
            args: args.iter().map(|&w| rw(w)).collect(),
        },
    }
}

/* ------------------------------------------------------------------ */
/* MDL code length & cycle estimate                                    */
/* ------------------------------------------------------------------ */

/// the description length of a circuit in bits, under a per-atom code
/// table (log2 wire-name bits). The library's two-part cost counts
/// ONLY op_ids actually referenced by InventedOp atoms — an unreferenced
/// vocabulary entry costs nothing (minting alone must not pessimize).
pub fn compressed_bits(c: &Circuit) -> u64 {
    let n = c.arena.len().max(1) as u64;
    let w_bits = 64 - (n.leading_zeros() as u64);
    let mut referenced: FxSet<u32> = FxSet::with_hasher(FxBuild);
    for a in &c.arena {
        if let Atom::InventedOp { op_id, .. } = a {
            referenced.insert(*op_id);
        }
    }
    let mut bits = 0u64;
    for a in &c.arena {
        bits += match a {
            Atom::ConstZero | Atom::ConstOne => 2,
            Atom::InputBit { .. } => 2 + w_bits,
            Atom::And(_, _) | Atom::Xor(_, _) => 2 + 2 * w_bits,
            Atom::MemLoad { .. } => 3 + 5 * w_bits,
            Atom::MemStore { .. } => 3 + 13 * w_bits,
            Atom::If { .. } => 3 + 3 * w_bits,
            Atom::Emit { .. } => 6 + 8 * w_bits,
            Atom::InventedOp { args, .. } => 3 + 8 + (args.len() as u64) * w_bits,
        };
    }
    // the two-part code: each REFERENCED library body is amortized
    for abs in &c.library {
        if referenced.contains(&abs.op_id) {
            bits += compressed_bits(&abs.body) / 2;
        }
    }
    bits
}

/// dynamic cycle estimate: 1 per logic/If atom, 3 per memory op
/// (L1 latency), 2 per Emit / InventedOp dispatch
pub fn dynamic_cycles(c: &Circuit) -> u64 {
    let mut cycles = 0u64;
    for a in &c.arena {
        cycles += match a {
            Atom::ConstZero | Atom::ConstOne | Atom::InputBit { .. } => 0,
            Atom::And(_, _) | Atom::Xor(_, _) | Atom::If { .. } => 1,
            Atom::MemLoad { .. } | Atom::MemStore { .. } => 3,
            Atom::Emit { .. } | Atom::InventedOp { .. } => 2,
        };
    }
    cycles
}

pub fn fitness(c: &Circuit, failed: u32) -> GenesisFitness {
    GenesisFitness {
        counterexamples_failed: failed,
        dynamic_cycles: dynamic_cycles(c),
        compressed_code_bits: compressed_bits(c),
    }
}

/* ------------------------------------------------------------------ */
/* the bit-level evaluator — (Regs, Mem, Trace)                        */
/* ------------------------------------------------------------------ */

/// a flat byte memory: address -> byte (unset addresses read 0)
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FlatMem {
    pub bytes: FxMap<u64, u8>,
}

impl FlatMem {
    pub fn read(&self, addr: u64) -> u8 {
        self.bytes.get(&addr).copied().unwrap_or(0)
    }
    pub fn write(&mut self, addr: u64, v: u8) {
        self.bytes.insert(addr, v);
    }
}

/// the full universal state the evaluator walks
#[derive(Clone, Debug, Default)]
pub struct UniversalState {
    /// per-wire values (None = poison); loads yield bytes, stores the
    /// written address, Emits the payload — the plane is untyped u64
    pub w: Vec<Option<u64>>,
    pub mem: FlatMem,
    /// (tag, payload) per Emit, in order — THE pinned invariant
    pub trace: Vec<(u32, u64)>,
}

impl UniversalState {
    /// pack the regs_out wires into one word (the bridge checker)
    pub fn regs_bits(&self, c: &Circuit) -> Option<u64> {
        if c.regs_out.len() > 64 {
            return None;
        }
        let mut out = 0u64;
        for (k, &w) in c.regs_out.iter().enumerate() {
            out |= self.w[w as usize]? << k;
        }
        Some(out)
    }
}

/// evaluate a circuit on one input tuple. Poison propagates. Memory is
/// sequential: stores write the shared FlatMem as the arena executes;
/// loads read the latest state (the McCarthy semantics the elision
/// axioms are sound over).
pub fn eval_circuit(c: &Circuit, args: &[u64]) -> Option<UniversalState> {
    let mut st = UniversalState::default();
    st.w = vec![None; c.arena.len()];
    for (&(arg, bit), &wire) in c.inputs.iter() {
        let a = args.get(arg as usize).copied()?;
        st.w[wire as usize] = Some((a >> (bit & 63)) & 1);
    }
    for (i, a) in c.arena.iter().enumerate() {
        let wid = i as WireId;
        let val = match a {
            Atom::ConstZero => Some(0u64),
            Atom::ConstOne => Some(1u64),
            Atom::InputBit { .. } => st.w[wid as usize],
            Atom::And(x, y) => binop(&st, *x, *y, |a, b| a & b),
            Atom::Xor(x, y) => binop(&st, *x, *y, |a, b| a ^ b),
            Atom::If { c: cc, t, f } => match (st.w[*cc as usize], st.w[*t as usize], st.w[*f as usize]) {
                (Some(1), Some(tv), _) => Some(tv),
                (Some(0), _, Some(fv)) => Some(fv),
                (Some(_), _, _) => None, // non-boolean condition — poison
                _ => None,
            },
            Atom::MemLoad { mem, addr } => {
                st.w[*mem as usize]?; // epoch must be live
                let full = addr_word(&st, addr)?;
                Some(st.mem.read(full) as u64)
            }
            Atom::MemStore { mem, addr, val } => {
                st.w[*mem as usize]?; // epoch must be live
                let full = addr_word(&st, addr)?;
                let mut byte = 0u8;
                for (k, vw) in val.iter().enumerate() {
                    byte |= (st.w[*vw as usize]? as u8) << k;
                }
                st.mem.write(full, byte);
                Some(full) // the new epoch marker
            }
            Atom::Emit { tag, payload } => {
                let mut p = 0u64;
                for (k, pw) in payload.iter().enumerate() {
                    p |= st.w[*pw as usize]? << k;
                }
                st.trace.push((*tag, p));
                Some(p)
            }
            Atom::InventedOp { op_id, args: wargs } => {
                let abs = c.library.get(*op_id as usize)?;
                let mut vals = Vec::with_capacity(wargs.len());
                for &w in wargs {
                    vals.push(st.w[w as usize]);
                }
                eval_inlined(&abs.body, &vals, &mut st)
            }
        };
        st.w[wid as usize] = val;
    }
    Some(st)
}

/// inline-evaluate an abstraction body: the body's first `arity` arena
/// atoms are its InputBit slots, bound positionally to `arg_vals`;
/// internal wires evaluate at a base offset into the caller's state
/// (memory and trace effects are shared, as intended).
fn eval_inlined(body: &Circuit, arg_vals: &[Option<u64>], st: &mut UniversalState) -> Option<u64> {
    let n_inputs = body.inputs.len();
    if body.arena.is_empty() {
        return None;
    }
    // bind the input slots positionally (ascending wire order = arg
    // order — the mint's contract)
    let mut input_wires: Vec<WireId> = body.inputs.values().copied().collect();
    input_wires.sort_unstable();
    if input_wires.len() != arg_vals.len() {
        return None; // arity mismatch — poison
    }
    let base = st.w.len();
    st.w.extend(std::iter::repeat(None).take(body.arena.len()));
    let bw = |w: WireId| (base + w as usize) as usize; // body wire -> st slot
    for (k, &w) in input_wires.iter().enumerate() {
        st.w[bw(w)] = arg_vals[k];
    }
    for i in 0..body.arena.len() {
        let wid = i as WireId;
        let val = match &body.arena[i] {
            Atom::ConstZero => Some(0u64),
            Atom::ConstOne => Some(1u64),
            Atom::InputBit { .. } => st.w[bw(wid)],
            Atom::And(x, y) => match (st.w[bw(*x)], st.w[bw(*y)]) {
                (Some(a), Some(b)) => Some(a & b),
                _ => None,
            },
            Atom::Xor(x, y) => match (st.w[bw(*x)], st.w[bw(*y)]) {
                (Some(a), Some(b)) => Some(a ^ b),
                _ => None,
            },
            Atom::If { c, t, f } => match (st.w[bw(*c)], st.w[bw(*t)], st.w[bw(*f)]) {
                (Some(1), Some(tv), _) => Some(tv),
                (Some(0), _, Some(fv)) => Some(fv),
                _ => None,
            },
            Atom::MemLoad { mem, addr } => {
                st.w[bw(*mem)]?;
                let a0 = st.w[bw(addr[0])]?;
                let a1 = st.w[bw(addr[1])]?;
                let a2 = st.w[bw(addr[2])]?;
                let a3 = st.w[bw(addr[3])]?;
                let full = (a0 << 48) | (a1 << 32) | (a2 << 16) | a3;
                Some(st.mem.read(full) as u64)
            }
            Atom::MemStore { mem, addr, val } => {
                st.w[bw(*mem)]?;
                let a0 = st.w[bw(addr[0])]?;
                let a1 = st.w[bw(addr[1])]?;
                let a2 = st.w[bw(addr[2])]?;
                let a3 = st.w[bw(addr[3])]?;
                let full = (a0 << 48) | (a1 << 32) | (a2 << 16) | a3;
                let mut byte = 0u8;
                for (k, vw) in val.iter().enumerate() {
                    byte |= (st.w[bw(*vw)]? as u8) << k;
                }
                st.mem.write(full, byte);
                Some(full)
            }
            Atom::Emit { tag, payload } => {
                let mut p = 0u64;
                for (k, pw) in payload.iter().enumerate() {
                    p |= st.w[bw(*pw)]? << k;
                }
                st.trace.push((*tag, p));
                Some(p)
            }
            Atom::InventedOp { op_id, args } => {
                let abs = body.library.get(*op_id as usize)?;
                let vals: Vec<Option<u64>> = args.iter().map(|&w| st.w[bw(w)]).collect();
                eval_inlined(&abs.body, &vals, st)
            }
        };
        st.w[bw(wid)] = val;
    }
    st.w[base + body.arena.len() - 1]
}

fn binop(st: &UniversalState, x: WireId, y: WireId, f: impl Fn(u64, u64) -> u64) -> Option<u64> {
    match (st.w[x as usize], st.w[y as usize]) {
        (Some(a), Some(b)) => Some(f(a, b)),
        _ => None,
    }
}

fn addr_word(st: &UniversalState, addr: &[WireId; 4]) -> Option<u64> {
    let a0 = st.w[addr[0] as usize]?;
    let a1 = st.w[addr[1] as usize]?;
    let a2 = st.w[addr[2] as usize]?;
    let a3 = st.w[addr[3] as usize]?;
    Some((a0 << 48) | (a1 << 32) | (a2 << 16) | a3)
}

/* ------------------------------------------------------------------ */
/* the spec: the original as a black-box transition                    */
/* ------------------------------------------------------------------ */

/// the behavioral spec: the original region as a black-box transition
/// the CEGIS oracle samples.
#[derive(Clone, Debug)]
pub struct TransitionSpec {
    pub n_args: u32,
    pub width: u32,
    /// the original circuit (the incumbent)
    pub orig: Circuit,
}

impl TransitionSpec {
    pub fn orig_eval(&self, args: &[u64]) -> Option<UniversalState> {
        eval_circuit(&self.orig, args)
    }

    /// THE acceptance oracle — the three-part equality of the
    /// directive: candidate ≡ original on ONE tuple iff
    /// (1) Trace equal (exact events, exact order) — pinned,
    /// (2) Mem equal (the full final byte state),
    /// (3) Regs equal (the live-out wires' values, pairwise).
    pub fn matches_on(&self, cand: &Circuit, args: &[u64]) -> bool {
        let o = match self.orig_eval(args) {
            Some(o) => o,
            None => return true, // orig poison ⇒ vacuous
        };
        let c = match eval_circuit(cand, args) {
            Some(c) => c,
            None => return false, // candidate poisoned where orig didn't
        };
        if o.trace != c.trace {
            return false;
        }
        if o.mem != c.mem {
            return false;
        }
        if self.orig.regs_out.len() != cand.regs_out.len() {
            return false;
        }
        self.orig
            .regs_out
            .iter()
            .zip(cand.regs_out.iter())
            .all(|(&ow, &cw)| o.w[ow as usize] == c.w[cw as usize])
    }

    /// the CEGIS driver: ONE counterexample where cand differs from
    /// orig (corners first — the v2.24 prefilter lesson — then the
    /// fuzz battery), or None ⇒ no divergence in the sampled space.
    pub fn find_counterexample(
        &self,
        cand: &Circuit,
        rng: &mut crate::oracle::SplitMix64,
    ) -> Option<Vec<u64>> {
        for args in corner_tuples(self.n_args) {
            if !self.matches_on(cand, &args) {
                return Some(args);
            }
        }
        for _ in 0..64 {
            let args: Vec<u64> = (0..self.n_args).map(|_| rng.next()).collect();
            if !self.matches_on(cand, &args) {
                return Some(args);
            }
        }
        None
    }
}

/// deterministic corner tuples: all-zero, all-ones, each arg swept
/// through {1, FF, FFFF, sign, max} on a zero background
pub fn corner_tuples(n_args: u32) -> Vec<Vec<u64>> {
    let mut out = vec![vec![0u64; n_args as usize], vec![u64::MAX; n_args as usize]];
    for i in 0..n_args as usize {
        for v in [1u64, 0xFF, 0xFFFF, 0x8000_0000_0000_0000, 0x7FFF_FFFF_FFFF_FFFF] {
            let mut t = vec![0u64; n_args as usize];
            t[i] = v;
            out.push(t);
        }
    }
    out
}

/* ------------------------------------------------------------------ */
/* the McCarthy memory axioms (universal, zero domain knowledge)       */
/* ------------------------------------------------------------------ */

/// McCarthy axiom — dead store elision:
///   Write(Write(M, A, V1), A, V2) → Write(M, A, V2)
/// A store fully overwritten by a LATER store to the same address,
/// with no intervening load of that address, is dead. Sound over the
/// sequential evaluator: no observable (Mem_out, any load, Trace)
/// reads the earlier value.
pub fn elide_dead_store(c: &mut Circuit) -> bool {
    let mut dead: FxSet<usize> = FxSet::with_hasher(FxBuild);
    // the elided store's output wire forwards to its `mem` input (the
    // epoch chain re-links through the removal)
    let mut forward: FxMap<WireId, WireId> = fx_map(8);
    for i in 0..c.arena.len() {
        if let Atom::MemStore { addr: a1, mem, .. } = &c.arena[i] {
            for j in i + 1..c.arena.len() {
                match &c.arena[j] {
                    Atom::MemLoad { .. } => {
                        // SOUNDNESS: a load between the two stores might
                        // alias the stored address through different wires
                        // (wire equality cannot prove distinctness), and it
                        // would observe the dead store's value. Only a
                        // load-free window is provably safe.
                        break;
                    }
                    Atom::MemStore { addr: a2, .. } if a1[..] == a2[..] => {
                        dead.insert(i); // same-address overwrite, no load between
                        forward.insert(i as WireId, *mem);
                        break;
                    }
                    _ => {}
                }
            }
        }
    }
    if dead.is_empty() {
        return false;
    }
    splice_and_remove(c, &dead, &forward);
    true
}

/// McCarthy axiom — redundant store elision:
///   Write(M, A, Read(M, A)) → M
/// A store of exactly the value a load just read from the same address
/// (with no intervening write to it) is a no-op.
pub fn elide_redundant_store(c: &mut Circuit) -> bool {
    let mut dead: FxSet<usize> = FxSet::with_hasher(FxBuild);
    for i in 0..c.arena.len() {
        if let Atom::MemLoad { addr, .. } = &c.arena[i] {
            let load_out = i as WireId;
            for j in i + 1..c.arena.len() {
                match &c.arena[j] {
                    Atom::MemStore { addr: sa, val, .. } => {
                        if sa[..] == addr[..] && val.iter().all(|&w| w == load_out) {
                            dead.insert(j);
                        }
                        break; // any store to this addr ends the window
                    }
                    _ => {}
                }
            }
        }
    }
    if dead.is_empty() {
        return false;
    }
    // the no-op store's output forwards to its `mem` input (the epoch
    // it leaves untouched)
    let mut forward: FxMap<WireId, WireId> = fx_map(8);
    for &j in dead.iter() {
        if let Atom::MemStore { mem, .. } = &c.arena[j] {
            forward.insert(j as WireId, *mem);
        }
    }
    splice_and_remove(c, &dead, &forward);
    true
}

/// McCarthy axiom — Read-over-Write forwarding:
///   Read(Write(M, A, V), A) → V
/// A load from exactly the address the last store wrote (same addr
/// wires, no intervening store) forwards the stored bits. The load
/// atom is replaced by a wire-alias: every reference to its output is
/// re-pointed at the stored byte. In the byte plane the stored VALUE
/// is 8 separate bit-wires while the load's output is one byte-valued
/// wire, so the forward is only legal when the stored value IS a
/// single wire replicated — i.e. the store's val wires are 8 copies of
/// one bit (the bit-plane encoding). Otherwise the fold doesn't fire
/// (soundness over completeness — a full byte-packer is future work).
pub fn fold_read_over_write(c: &mut Circuit) -> bool {
    let mut aliases: FxMap<WireId, WireId> = fx_map(8);
    for i in 0..c.arena.len() {
        if let Atom::MemLoad { addr: la, .. } = &c.arena[i] {
            for j in (0..i).rev() {
                match &c.arena[j] {
                    Atom::MemStore { addr: sa, val, .. } if sa[..] == la[..] => {
                        // the store is the last writer; forward only a
                        // CONST-ZERO byte: a replicated bit b stores the
                        // byte 0xFF·b, and only b==0 keeps byte == bit
                        // (soundness over completeness)
                        let v0 = val[0];
                        if val.iter().all(|&w| w == v0)
                            && matches!(c.arena.get(v0 as usize), Some(Atom::ConstZero))
                        {
                            aliases.insert(i as WireId, v0);
                        }
                        break;
                    }
                    Atom::MemStore { .. } => break, // another store intervened
                    _ => {}
                }
            }
        }
    }
    if aliases.is_empty() {
        return false;
    }
    // re-point every reference to an aliased load at the stored bit
    let n = c.arena.len();
    let mut dead: FxSet<usize> = FxSet::with_hasher(FxBuild);
    let resolve = |w: WireId| -> WireId { aliases.get(&w).copied().unwrap_or(w) };
    for i in 0..n {
        let a = remap_atom(&c.arena[i], &resolve);
        c.arena[i] = a;
    }
    c.regs_out = c.regs_out.iter().map(|&w| resolve(w)).collect();
    c.trace = c.trace.iter().map(|&w| resolve(w)).collect();
    if let Some(m) = c.mem_root {
        c.mem_root = Some(resolve(m));
    }
    for &lw in aliases.keys() {
        dead.insert(lw as usize);
    }
    c.remove_atoms(&dead);
    true
}

/// run all three memory axioms to fixpoint; returns the number fired
pub fn memory_axiom_pass(c: &mut Circuit) -> u32 {
    let mut fired = 0u32;
    loop {
        let mut any = false;
        if elide_dead_store(c) {
            fired += 1;
            any = true;
        }
        if elide_redundant_store(c) {
            fired += 1;
            any = true;
        }
        if fold_read_over_write(c) {
            fired += 1;
            any = true;
        }
        if !any {
            break;
        }
    }
    fired
}

/* ------------------------------------------------------------------ */
/* Wake-Sleep crystallization                                          */
/* ------------------------------------------------------------------ */

/// WAKE phase — algebraic collapse to fixpoint, then dead-code
/// elimination, then vocabulary minting.
///
/// Collapse rules (the self-invented "iteration 1" axioms the growth
/// loop's own output teaches it):
///   And(x, x) → x        (idempotence)
///   Xor(x, x) → ConstZero (cancellation)
///   Xor(x, ConstZero) → x (identity — the growth loop's zero-feeding
///                          gates vanish)
///
/// After the fixpoint, DCE removes every atom unreachable from the
/// roots (regs_out ∪ trace ∪ mem_root) — memory/trace atoms are roots
/// by construction, so the pinned planes can never be swept.
///
/// SLEEP phase (minting): a repeated gate CLASS (≥ min_uses input-bit
/// AND gates — the "extractor" class) mints an InventedAbstraction.
/// Minting alone does not rewrite uses (that substitution engine is
/// the next round's work), and an unreferenced entry costs zero MDL —
/// so the mint is honest vocabulary, never a pessimization.
pub fn crystallize_abstractions(c: &mut Circuit, min_uses: usize) -> u32 {
    // WAKE: collapse to fixpoint. Each pass scans for the algebraic
    // collapses, re-points every reference at the collapse target, and
    // REMOVES the matched gates — the arena strictly shrinks whenever a
    // pass finds anything, so the fixpoint is reached (the first draft
    // only re-pointed references and re-matched the same gates forever).
    let mut passes = 0u32;
    loop {
        let zero = c.emit(Atom::ConstZero);
        let mut remap: FxMap<WireId, WireId> = fx_map(16);
        let mut dead: FxSet<usize> = FxSet::with_hasher(FxBuild);
        let is_zero = |w: WireId, c: &Circuit| -> bool {
            w == zero || matches!(c.arena.get(w as usize), Some(Atom::ConstZero))
        };
        for (i, a) in c.arena.iter().enumerate() {
            let w = i as WireId;
            match a {
                Atom::And(x, y) if x == y => {
                    remap.insert(w, *x);
                    dead.insert(i);
                }
                Atom::Xor(x, y) if x == y => {
                    remap.insert(w, zero);
                    dead.insert(i);
                }
                Atom::Xor(x, y) if is_zero(*x, c) || is_zero(*y, c) => {
                    let other = if is_zero(*x, c) { *y } else { *x };
                    remap.insert(w, other);
                    dead.insert(i);
                }
                _ => {}
            }
        }
        if dead.is_empty() {
            break; // fixpoint (the scratch zero, if unreferenced, dies in DCE)
        }
        splice_and_remove(c, &dead, &remap);
        passes += 1;
    }
    // DCE: keep only atoms reachable from the roots
    dead_code_eliminate(c);
    // SLEEP: mint the extractor-class vocabulary (inert until a use
    // rewrites to reference it — zero MDL until then)
    let mut minted = 0u32;
    let mut extractor_class = 0usize;
    let n_in = c.inputs.len() as u32;
    for a in &c.arena {
        if let Atom::And(x, y) = a {
            if *x < n_in && *y < n_in {
                extractor_class += 1;
            }
        }
    }
    if extractor_class >= min_uses && min_uses >= 2 {
        let op_id = c.library.len() as u32;
        let mut body = Circuit::default();
        body.n_args = 2;
        body.width = 1;
        let a0 = body.emit(Atom::InputBit { arg: 0, bit: 0 });
        let a1 = body.emit(Atom::InputBit { arg: 1, bit: 0 });
        body.inputs.insert((0, 0), a0);
        body.inputs.insert((1, 0), a1);
        let and = body.emit(Atom::And(a0, a1));
        body.regs_out = vec![and];
        c.library.push(InventedAbstraction {
            op_id,
            arity: 2,
            body,
            compression_gain_bits: (extractor_class as u64 - 1) * 16,
            uses: extractor_class as u32,
        });
        minted += 1;
    }
    minted + passes
}

/// remove every atom not reachable from (regs_out ∪ trace ∪ mem_root);
/// Emit atoms stay alive because the trace wires ARE their outputs
pub fn dead_code_eliminate(c: &mut Circuit) -> bool {
    let mut live: FxSet<WireId> = FxSet::with_hasher(FxBuild);
    let mut stack: Vec<WireId> = Vec::new();
    stack.extend(c.regs_out.iter().copied());
    stack.extend(c.trace.iter().copied());
    if let Some(m) = c.mem_root {
        stack.push(m);
    }
    while let Some(w) = stack.pop() {
        if !live.insert(w) {
            continue;
        }
        if (w as usize) < c.arena.len() {
            for d in atom_deps(&c.arena[w as usize]) {
                stack.push(d);
            }
        }
    }
    let mut dead: FxSet<usize> = FxSet::with_hasher(FxBuild);
    for i in 0..c.arena.len() {
        if !live.contains(&(i as WireId)) {
            dead.insert(i);
        }
    }
    if dead.is_empty() {
        return false;
    }
    c.remove_atoms(&dead);
    true
}

/// the wires an atom reads
pub fn atom_deps(a: &Atom) -> Vec<WireId> {
    match a {
        Atom::ConstZero | Atom::ConstOne | Atom::InputBit { .. } => vec![],
        Atom::And(x, y) | Atom::Xor(x, y) => vec![*x, *y],
        Atom::If { c, t, f } => vec![*c, *t, *f],
        Atom::MemLoad { mem, addr } => {
            let mut d = vec![*mem];
            d.extend(addr.iter());
            d
        }
        Atom::MemStore { mem, addr, val } => {
            let mut d = vec![*mem];
            d.extend(addr.iter());
            d.extend(val.iter());
            d
        }
        Atom::Emit { payload, .. } => payload.to_vec(),
        Atom::InventedOp { args, .. } => args.clone(),
    }
}

/// every wire transitively feeding the roots (the never-prune set)
pub fn pinned_wires(c: &Circuit) -> FxSet<WireId> {
    let mut pinned: FxSet<WireId> = FxSet::with_hasher(FxBuild);
    let mut stack: Vec<WireId> = Vec::new();
    stack.extend(c.regs_out.iter().copied());
    stack.extend(c.trace.iter().copied());
    if let Some(m) = c.mem_root {
        stack.push(m);
    }
    while let Some(w) = stack.pop() {
        if !pinned.insert(w) {
            continue;
        }
        if (w as usize) < c.arena.len() {
            for d in atom_deps(&c.arena[w as usize]) {
                stack.push(d);
            }
        }
    }
    pinned
}

/* ------------------------------------------------------------------ */
/* the universal loop: synthesize_any_code                             */
/* ------------------------------------------------------------------ */

/// search config (the directive defaults: 200-step, +40% ridge)
pub struct GenesisConfig {
    pub budget_steps: usize,
    pub ridge_pct: u32,
    pub min_uses: usize,
}

impl Default for GenesisConfig {
    fn default() -> Self {
        GenesisConfig { budget_steps: 200, ridge_pct: 40, min_uses: 3 }
    }
}

#[derive(Clone, Debug)]
pub struct GenesisResult {
    pub best: Circuit,
    pub fitness: GenesisFitness,
    pub steps: u32,
    /// counterexamples the CEGIS oracle produced for REJECTED
    /// candidates (the constraint set that shaped the search) —
    /// informational, not a verdict
    pub cegis_counterexamples: u32,
    /// champion failures on the final acceptance battery (corners +
    /// fuzz) — MUST be 0 for any accepted result
    pub final_battery_failures: u32,
    pub crystallized: u32,
    pub memory_axiom_fires: u32,
}

/// THE UNIVERSAL ALIEN SYNTHESIZER — one blind algorithm for every
/// region of code:
///   * pass 0 runs the McCarthy memory axioms (pure wins, no search);
///   * the seed is 50% the empty program (nop returning 0 — zero
///     structural bias) and 50% the incumbent;
///   * each step applies one blind mutation of the combined
///     (Regs, Mem, Trace) graph, verifies on the accumulated CEGIS
///     constraint set, then hunts a fresh counterexample;
///   * acceptance is strict MDL-Pareto, with the v2.26 lesson fused:
///     a candidate inside the +ridge_pct% cycle window still lands if
///     its description length strictly drops (exploration through
///     more expensive forms toward a collapse);
///   * the champion register only ever holds battery-verified,
///     strict-Pareto wins.
pub fn synthesize_any_code(
    spec: &TransitionSpec,
    cfg: &GenesisConfig,
    rng: &mut crate::oracle::SplitMix64,
) -> GenesisResult {
    let orig = &spec.orig;
    let mut champ = orig.clone();
    let mut champ_fit = fitness(orig, 0);

    // pass 0 — the memory axioms (sound by construction: accepted
    // unconditionally, then re-verified by the final battery anyway)
    let mut mem_fires = 0u32;
    {
        let mut c = champ.clone();
        mem_fires = memory_axiom_pass(&mut c);
        if c.arena.len() < champ.arena.len() {
            let f = fitness(&c, 0);
            if !f.worse_than(&champ_fit) {
                champ = c;
                champ_fit = f;
            }
        }
    }

    // seed: 50% empty (nop returning 0), 50% incumbent
    let seed_empty = rng.next() & 1 == 0;
    let mut current = if seed_empty {
        let mut e = Circuit::with_inputs(spec.n_args, spec.width);
        // nop returning 0: every live-out wire reads ConstZero, the
        // trace skeleton and memory root are pinned to the original's
        let zero = e.emit(Atom::ConstZero);
        e.regs_out = vec![zero; orig.regs_out.len()];
        e.trace = orig.trace.clone();
        e.mem_root = orig.mem_root;
        e.library = orig.library.clone();
        e
    } else {
        champ.clone()
    };

    let mut cxs: Vec<Vec<u64>> = Vec::new();
    let mut crystallized = 0u32;
    let mut steps = 0u32;
    let mut plateau = 0u32;

    while (steps as usize) < cfg.budget_steps {
        steps += 1;
        let mut cand = current.clone();
        // one blind mutation over the universal moves
        let m = rng.next() % 4;
        let moved = match m {
            0 => grow_gate(&mut cand, rng),
            1 => rewire_reg(&mut cand, rng),
            2 => prune_tail_gate(&mut cand, rng),
            _ => memory_axiom_pass(&mut cand) > 0,
        };
        if !moved {
            continue;
        }
        // verify on the accumulated constraint set
        let mut failed = 0u32;
        for cx in &cxs {
            if !spec.matches_on(&cand, cx) {
                failed += 1;
            }
        }
        // fresh counterexample hunt (the CEGIS oracle call)
        if failed == 0 {
            if let Some(cx) = spec.find_counterexample(&cand, rng) {
                cxs.push(cx);
                failed += 1;
            }
        }
        let cand_fit = fitness(&cand, failed);
        let base_fit = fitness(&current, 0);
        let accept = if failed == 0 {
            !cand_fit.worse_than(&base_fit)
                || (cand_fit.dynamic_cycles
                    <= base_fit.dynamic_cycles * (100 + cfg.ridge_pct as u64) / 100
                    && cand_fit.compressed_code_bits < base_fit.compressed_code_bits)
        } else {
            // CEGIS growth: keep a constraint-violator only if it
            // satisfies MORE of the constraint set than the incumbent
            let cur_failed: u32 =
                cxs.iter().filter(|cx| !spec.matches_on(&current, cx)).count() as u32;
            failed < cur_failed
        };
        if accept {
            if failed == 0 {
                // battery-verified this step — champion-eligible
                let f = fitness(&cand, 0);
                if !f.worse_than(&champ_fit) {
                    champ = cand.clone();
                    champ_fit = f;
                }
            }
            current = cand;
            plateau = 0;
        } else {
            plateau += 1;
            if plateau > 8 {
                current = champ.clone(); // the walk collapsed — reseed
                plateau = 0;
            }
        }
        // Wake-Sleep every 32 steps
        if steps % 32 == 0 {
            crystallized += crystallize_abstractions(&mut current, cfg.min_uses);
        }
    }

    // final honesty battery: corners + fuzz; the champion must be
    // equivalent to the original on every sampled tuple
    let mut final_cx = 0u32;
    for t in corner_tuples(spec.n_args) {
        if !spec.matches_on(&champ, &t) {
            final_cx += 1;
        }
    }
    for _ in 0..128 {
        let t: Vec<u64> = (0..spec.n_args).map(|_| rng.next()).collect();
        if !spec.matches_on(&champ, &t) {
            final_cx += 1;
        }
    }

    GenesisResult {
        best: champ,
        fitness: champ_fit,
        steps,
        cegis_counterexamples: cxs.len() as u32,
        final_battery_failures: final_cx,
        crystallized,
        memory_axiom_fires: mem_fires,
    }
}

/* the blind mutation moves */

/// grow one random And/Xor gate over existing wires (the invent-from-
/// scratch move — everything else is patterns of these)
pub fn grow_gate(c: &mut Circuit, rng: &mut crate::oracle::SplitMix64) -> bool {
    let n = c.arena.len() as u64;
    if n < 2 {
        return false;
    }
    let x = (rng.next() % n) as u32;
    let mut y = (rng.next() % n) as u32;
    if x == y {
        y = ((y + 1) as u64 % n) as u32;
    }
    let gate = if rng.next() & 1 == 0 { Atom::And(x, y) } else { Atom::Xor(x, y) };
    c.emit(gate);
    true
}

/// rewire one random live-out bit to another live wire
pub fn rewire_reg(c: &mut Circuit, rng: &mut crate::oracle::SplitMix64) -> bool {
    if c.regs_out.is_empty() || c.arena.is_empty() {
        return false;
    }
    let i = (rng.next() % c.regs_out.len() as u64) as usize;
    let v = (rng.next() % c.arena.len() as u64) as u32;
    c.regs_out[i] = v;
    true
}

/// prune the tail gate if nothing references it (mid-arena removals
/// would need full renumbering mid-walk — remove_atoms does it, but
/// the walk only ever shrinks at the tip to stay O(1))
pub fn prune_tail_gate(c: &mut Circuit, _rng: &mut crate::oracle::SplitMix64) -> bool {
    let pinned = pinned_wires(c);
    let last = match c.arena.len().checked_sub(1) {
        Some(l) => l,
        None => return false,
    };
    let last_input = c.inputs.len();
    if last < last_input {
        return false; // would prune an input slot
    }
    if pinned.contains(&(last as u32)) {
        return false;
    }
    c.arena.pop();
    true
}

/* ------------------------------------------------------------------ */
/* trace-barrier slicing (the anti-explosion decomposition)            */
/* ------------------------------------------------------------------ */

/// Hierarchical Trace-Segment Slicing: cut at Trace barriers (Emit
/// atoms) into overlapping 8–32-node micro-windows; each window gets
/// the universal loop, winners reify, then the next level re-slices.
/// (This round ships the slicer + per-window verification wiring; the
/// hierarchical reify-up loop lands with the sleep-phase engine.)
pub fn slice_at_barriers(c: &Circuit) -> Vec<(usize, usize)> {
    let mut cuts = vec![0usize];
    for (i, a) in c.arena.iter().enumerate() {
        if matches!(a, Atom::Emit { .. }) {
            cuts.push(i + 1);
        }
    }
    cuts.push(c.arena.len());
    cuts.sort_unstable();
    cuts.dedup();
    let mut windows = Vec::new();
    let mut start = 0usize;
    while start < c.arena.len() {
        let mut end = start + 32;
        if let Some(&b) = cuts.iter().find(|&&b| b >= start + 8 && b <= start + 32) {
            end = b;
        }
        end = end.min(c.arena.len());
        if end <= start {
            break;
        }
        windows.push((start, end));
        if end >= c.arena.len() {
            break;
        }
        // overlap: the next window starts half a window back
        start = end.saturating_sub(16).max(start + 8);
    }
    windows
}

/* ------------------------------------------------------------------ */
/* the Node-tree bridge (job.rs interop for the selftest showcase)     */
/* ------------------------------------------------------------------ */

/// build a Genesis circuit from a pure-ALU Node tree: every leaf and
/// inner node bit-blasts to the atom basis (Arg → input wires, Const
/// → ConstZero/One per bit, Xor/And direct, Or and Add via De Morgan
/// and a ripple-carry adder of pure And/Xor — the "integer addition
/// is just a network of AND and XOR" claim, made literal)
pub fn node_to_circuit(t: &crate::job::Node, width: u32) -> Option<Circuit> {
    let args = count_args(t);
    let mut c = Circuit::with_inputs(args, width);
    let w = tree_bits(&mut c, t, width)?;
    c.regs_out = w;
    Some(c)
}

fn count_args(t: &crate::job::Node) -> u32 {
    let mut m = 0u32;
    fn walk(n: &crate::job::Node, m: &mut u32) {
        if let crate::job::Node::Arg { idx } = n {
            *m = (*m).max(idx + 1);
        }
        n.for_each_kid(|k| walk(k, m));
    }
    walk(t, &mut m);
    m.max(1)
}

/// bit-blast a Node tree into atom wires (width wires per word)
fn tree_bits(c: &mut Circuit, t: &crate::job::Node, width: u32) -> Option<Vec<WireId>> {
    use crate::job::Node;
    Some(match t {
        Node::Arg { idx } => (0..width)
            .map(|b| c.inputs.get(&(*idx, b)).copied())
            .collect::<Option<Vec<_>>>()?,
        Node::Const { v } => {
            let val: u64 = v.parse().ok()?;
            (0..width)
                .map(|b| {
                    Some(if (val >> b) & 1 == 1 {
                        c.emit(Atom::ConstOne)
                    } else {
                        c.emit(Atom::ConstZero)
                    })
                })
                .collect::<Option<Vec<_>>>()?
        }
        Node::Xor { kids } => {
            let a = tree_bits(c, &kids.0, width)?;
            let b = tree_bits(c, &kids.1, width)?;
            a.iter().zip(b.iter()).map(|(&x, &y)| c.emit(Atom::Xor(x, y))).collect()
        }
        Node::And { kids } => {
            let a = tree_bits(c, &kids.0, width)?;
            let b = tree_bits(c, &kids.1, width)?;
            a.iter().zip(b.iter()).map(|(&x, &y)| c.emit(Atom::And(x, y))).collect()
        }
        Node::Or { kids } => {
            // a|b = ~(~a & ~b) per bit — 4 gates/bit on the pure basis
            let a = tree_bits(c, &kids.0, width)?;
            let b = tree_bits(c, &kids.1, width)?;
            (0..width as usize)
                .map(|k| Some(or_gate(c, a[k], b[k])))
                .collect::<Option<Vec<_>>>()?
        }
        Node::Add { kids } => {
            // ripple-carry adder: s = a^b^c, c' = maj(a,b,c) built of
            // And/Xor — addition as a literal AND/XOR network
            let a = tree_bits(c, &kids.0, width)?;
            let b = tree_bits(c, &kids.1, width)?;
            let mut out = Vec::with_capacity(width as usize);
            let mut carry = c.emit(Atom::ConstZero);
            for k in 0..width as usize {
                let axb = c.emit(Atom::Xor(a[k], b[k]));
                let s = c.emit(Atom::Xor(axb, carry));
                let aab = c.emit(Atom::And(a[k], b[k]));
                let aac = c.emit(Atom::And(a[k], carry));
                let bbc = c.emit(Atom::And(b[k], carry));
                let o1 = or_gate(c, aab, aac);
                let o2 = or_gate(c, o1, bbc);
                out.push(s);
                carry = o2;
            }
            out
        }
        _ => return None, // the bridge covers the pure-ALU subset
    })
}

fn or_gate(c: &mut Circuit, x: WireId, y: WireId) -> WireId {
    let one = c.emit(Atom::ConstOne);
    let nx = c.emit(Atom::Xor(x, one));
    let ny = c.emit(Atom::Xor(y, one));
    let nand = c.emit(Atom::And(nx, ny));
    c.emit(Atom::Xor(nand, one))
}

/* ------------------------------------------------------------------ */
/* the selftest showcases                                              */
/* ------------------------------------------------------------------ */

/// a (Regs, Mem, Trace) circuit exercising the full universal plane:
/// two same-address stores (the first is DEAD — the axiom demo), one
/// pinned Emit, and two loads (one of the stored address — the
/// Read-over-Write fold demo at the bit-plane encoding, one of a
/// second address). Addresses live in the 0..3 plane (two input bits
/// each) so the corner battery covers the reachable address space.
pub fn memory_showcase() -> Circuit {
    let mut c = Circuit::with_inputs(2, 16);
    let addr0 = [
        c.emit(Atom::ConstZero),
        c.emit(Atom::ConstZero),
        c.inputs[&(0, 8)],
        c.inputs[&(0, 0)],
    ];
    let addr1 = [
        c.emit(Atom::ConstZero),
        c.emit(Atom::ConstZero),
        c.inputs[&(1, 8)],
        c.inputs[&(1, 0)],
    ];
    // mem0: the initial epoch marker (an otherwise-unused input bit —
    // its VALUE is irrelevant; only its liveness threads the chain)
    let mem0 = c.inputs[&(0, 15)];
    // the stored byte: arg0's low 8 bits
    let val0: [WireId; 8] = (0..8).map(|b| c.inputs[&(0, b)]).collect::<Vec<_>>().try_into().unwrap();
    // store 1 (DEAD: same addr as store 2, no intervening load)
    let m1 = c.emit(Atom::MemStore { mem: mem0, addr: addr0, val: val0 });
    // store 2 (kills store 1)
    let m2 = c.emit(Atom::MemStore { mem: m1, addr: addr0, val: val0 });
    // the pinned external event (tag 1, payload = arg1's low byte)
    let payload: [WireId; 8] = (0..8).map(|b| c.inputs[&(1, b)]).collect::<Vec<_>>().try_into().unwrap();
    let e1 = c.emit(Atom::Emit { tag: 1, payload });
    c.trace.push(e1);
    // live load: the second address
    let l1 = c.emit(Atom::MemLoad { mem: m2, addr: addr1 });
    // fold candidate: reload of the stored address
    let l2 = c.emit(Atom::MemLoad { mem: m2, addr: addr0 });
    c.regs_out = vec![l1, l2];
    c.mem_root = Some(m2);
    c
}

/// count stores in a circuit (the elision selftest reads before/after)
pub fn count_stores(c: &Circuit) -> usize {
    c.arena.iter().filter(|a| matches!(a, Atom::MemStore { .. })).count()
}

/// a regs-only MDL showcase: self-dup gates the crystallizer must
/// collapse — And(x,x)→x, Xor(x,x)→0, Xor(0,0)→0 — the final live-out
/// is the constant 0 for every input, reached through 5 wasteful gates
pub fn regs_showcase() -> Circuit {
    let mut c = Circuit::with_inputs(2, 8);
    let b0 = c.inputs[&(0, 0)];
    let g1 = c.emit(Atom::And(b0, b0)); // → b0
    let g2 = c.emit(Atom::Xor(g1, g1)); // → 0
    let b1 = c.inputs[&(1, 0)];
    let g3 = c.emit(Atom::And(b1, b1)); // → b1
    let g4 = c.emit(Atom::Xor(g3, g3)); // → 0
    let g5 = c.emit(Atom::Xor(g2, g4)); // Xor(0,0) → 0
    c.regs_out = vec![g5];
    c
}

/// the node-tree showcase for the bridge: xor((a0&1)^(a1&1), a2&0) —
/// the CEGIS showcase shape the main engine already knows; genesis
/// must reproduce it bit-blasted from the atom basis alone
pub fn bridge_showcase_tree() -> crate::job::Node {
    use crate::job::Node;
    let and = |a: Node, b: Node| Node::And { kids: Rc::new((a, b)) };
    let xor = |a: Node, b: Node| Node::Xor { kids: Rc::new((a, b)) };
    let arg = |i: u32| Node::Arg { idx: i };
    let konst = |v: i64| Node::Const { v: v.to_string().into() };
    xor(
        xor(and(arg(0), konst(1)), and(arg(1), konst(1))),
        and(arg(2), konst(0)),
    )
}
