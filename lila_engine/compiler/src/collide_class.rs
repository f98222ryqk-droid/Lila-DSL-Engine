//! ============================================================================
//! v31 COLLIDE HANDLER CLASSIFICATION — the merged-pass / tight-window proof
//! ============================================================================
//!
//! The v30 probe attributed the pair@64K scan wall to ~63.5ns/A fixed
//! (15 same-A scans re-pay the window gather + A field loads) and 5.18
//! candidates/A of which only 1.82 touch (65% window overshoot: the 3x3
//! BOX area is 9r² against the circle's pi*r²). Both fall under ONE
//! compiler proof the engine cannot make alone:
//!
//!   * THE MERGE (N adjacent same-(A,radius) rows -> one A-walk against one
//!     shared grid) changes the GLOBAL handler invocation order — scan-major
//!     (row 1 all A's, row 2 all A's, ...) becomes A-major (A 1 all rows,
//!     A 2 all rows, ...). Order-irrelevance is a PROPERTY OF THE WRITTEN
//!     CODE, so only the compiler can prove it.
//!   * THE TIGHT WINDOW (drop window cells whose box cannot contain a
//!     candidate within r of A) narrows the candidate stream — observable
//!     exactly when a mid-scan handler mutates partner positions (the
//!     Task-15 mutation net pins that divergence class LIVE). Position-
//!     write-freedom is also a property of the written code.
//!
//! ## The classes
//!
//! Every fn is classified (call-transitively, draw-safe-fixpoint style):
//!
//!   * `Pure`  — NO effect at all: no stores (locals aside), no spawn/kill/
//!     audio/camera/save/goto/draw/collections, no state-advancing reads
//!     (rand, mnext). Reads are unrestricted (a Pure handler has no output
//!     channel — its reads cannot influence anything).
//!   * `Add`  — the ONLY writes are `g = g + e` / `g += e` on an INTEGER-
//!     family global (Fixed | UInt | SInt | Ang — the VM's adds WRAP, so
//!     every global lives in a ring Z/2^n and a multiset of increments
//!     sums order-independently), where every read in the closure is
//!     order-invariant:
//!       - no global that ANY Add fn RMWs — the phase-2 demote below; a
//!         read of an RMW'd global is order-sensitive (`if (hits > 10)
//!         hits += 1` interleaved with another handler's `hits += 1` is
//!         observable), EXCEPT the RMW's own base read (the positional
//!         first operand of the recognized form — the `hits` in
//!         `hits = hits + 1` is the ring operation itself). A second read
//!         of the target (`hits = hits + hits`) COUNTS and demotes.
//!       - no ENGINE-MID-PASS-WRITTEN entity field through a non-arg base.
//!         Mid-pass the engine writes exactly the synthesized
//!         `touch_<B>_<radius>` fields of the merged A types; reads through
//!         the a/b handler params are proven order-consistent (per-A row
//!         order is preserved inside the merge), reads through loop vars /
//!         lookups / call results are order-sensitive and lose the merge.
//!   * `Mut`  — anything else: one additive-incompatible store (incl.
//!     float globals — IEEE + is commutative but NOT associative, so a
//!     folded sequence of float RMWs is order-visible through rounding),
//!     one banned statement, one call into a Mut fn.
//!
//! ## pos_free(B)
//!
//! Independent per (handler, B-type): the handler's whole call closure
//! performs no store and no spawn-initializer write to an `x`/`y` field of
//! entity type B. This is the tight-window proof: a dropped candidate is
//! one whose STALE grid position lies in a dropped cell — outside the
//! r-ball — and without B-position writes its live position equals the
//! stale one, so it cannot touch. Spawn initializers COUNT (a reused slot
//! re-enumerates the candidate and re-reads the NEW row — spawn-written
//! x/y are observable through exactly that path). Writes to the A type's
//! or any other type's x/y do NOT count (A's position is cached per A-walk
//! in BOTH paths; other types are never candidates of this scan). Kills
//! do NOT count (the per-candidate liveness re-check covers them, in both
//! paths). A `Mut` row with pos_free(B) earns the SOLO tight window
//! (merged op, count 1 — no reordering, only the narrower gather);
//! `Pure`/`Add` rows may merge with their same-(A, radius) neighbors.
//!
//! ## Where it runs
//!
//! gameplay::lower_collides, AFTER the v22 group synthesis (the touch
//! fields exist — their names are the engine-mid-pass write set) and
//! BEFORE emitting the scan stmts. The classes never reach the wire: the
//! presence of a row inside OP_SPATSCAN_MERGED IS the proof's bit (the
//! op is the format-versioned surface; legacy OP_SPATSCAN keeps the exact
//! old semantics for everything the proof rejects — the mutation net cart
//! stays there on purpose).
//!
//! ## Soundness notes (the assumptions the rest of the tree must keep)
//!
//!   - The optimizer passes run AFTER this analysis and must never
//!     INTRODUCE an entity-field store the AST did not have (they preserve
//!     semantics — stores never appear from nothing; the physics pass
//!     compiles v21 STAY loops, not SpatScan rows).
//!   - The VM's integer adds wrap (`x +% y`, hAdd) — the ring argument.
//!   - Handlers run via vm.runValueCells; their only side channels are
//!     the statements this analysis walks.

use crate::ast::*;
use std::collections::{BTreeSet, HashMap, HashSet};

/// The per-fn write class. `Pure < Add < Mut` under max-join.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Cls {
    /// No effect at all.
    Pure,
    /// Additive wrapping RMW on integer globals only (order-invariant).
    Add,
    /// Everything else.
    Mut,
}

/// Per-fn transitive classification data (indexed parallel to prog.fns).
#[derive(Debug, Clone)]
pub struct FnClass {
    /// The effective class (own statements joined with every callee's).
    pub cls: Cls,
    /// Every global name read anywhere in the closure, EXCLUDING the
    /// positional base read of a recognized additive store.
    pub reads_globals: BTreeSet<String>,
    /// Every global name RMW'd (additive stores) in the closure.
    pub rmw_globals: BTreeSet<String>,
    /// Reads some `touch_*` field (engine mid-pass write set) through a
    /// param or a param-derived ident — SAFE (arg path).
    pub touch_params: bool,
    /// Reads some `touch_*` field through a NON-arg base (loop var,
    /// lookup, call result, unresolved) — order-sensitive.
    pub touch_nonarg: bool,
}

impl FnClass {
    /// May this fn participate in a MULTI-ROW merged pass (Pure, or Add
    /// with order-invariant reads)?
    pub fn merge_ok(&self) -> bool {
        match self.cls {
            Cls::Pure => true,
            Cls::Add => !self.touch_nonarg,
            Cls::Mut => false,
        }
    }
}

/// The touch-name set for the read rule. Passed by gameplay (every
/// synthesized `touch_<B>_<radius>` field name — the conservative union
/// over all A types: a read of ANY touch field through a non-arg path
/// demotes, even if the base's type is one this op never merges).
pub type TouchNames = HashSet<String>;

/// Builtin calls with NO state advance. Anything else that is neither a
/// user fn nor on this list demotes to Mut (conservative — a miss only
/// costs a merge, never correctness). `rand` and `mnext` are DELIBERATELY
/// absent: rand advances the LCG register, mnext stashes a page-0 cursor.
const PURE_BUILTINS: &[&str] = &[
    "key", "sin", "cos", "ang", "f32", "f64", "fsin", "fcos", "fsqrt", "fabs",
    "v4u", "v4ux", "v4uy", "v4uz", "v4uw", "v4uadd",
    "v4f", "v4fadd", "v4fsub", "v4fmul", "v4fdiv", "v4fdot",
    "fixed", "int", "anim", "count", "sum", "fmin", "fmax",
    "plen", "pfull", "mget", "mlen", "noise1", "noise2",
    "dist", "atan2", "rad", "swept_hit", "asset", "saved", "savedf", "frame",
];

/// Is this type integer-family (the additive ring)? Fixed = Q24.8 i32;
/// UInt/SInt = ring by width; Ang = u16 ticks. Bool excluded (1-bit stores
/// are not an arithmetic surface), F32/F64 excluded (IEEE + is not
/// associative — folded float RMW sequences are order-visible through
/// rounding).
fn add_family(ty: &Ty) -> bool {
    matches!(ty, Ty::Fixed | Ty::UInt(_) | Ty::SInt(_) | Ty::Ang)
}

/// The per-fn own scan result (pre-fixpoint).
#[derive(Debug, Clone, Default)]
struct Own {
    cls: Option<Cls>, // None = Pure so far; Some(Mut) is sticky
    reads_globals: BTreeSet<String>,
    rmw_globals: BTreeSet<String>,
    touch_params: bool,
    touch_nonarg: bool,
    /// call edges: (callee name, per-entity-param derivation of the args)
    calls: Vec<(String, Vec<bool>)>,
}

impl Own {
    fn mutify(&mut self) {
        self.cls = Some(Cls::Mut);
    }
    fn own_cls(&self) -> Cls {
        match self.cls {
            Some(Cls::Mut) => Cls::Mut,
            // stores decide: an RMW presence upgrades Pure -> Add
            _ if !self.rmw_globals.is_empty() => Cls::Add,
            _ => Cls::Pure,
        }
    }
}

/// Ident-derivation for the arg-path analysis: fn params and let-copies of
/// params are Arg; loop vars, other lets, call results are Other.
struct Env<'a> {
    params: &'a [(String, Ty)],
    /// let-name -> Some(source param) for `let x = a;` copies, None otherwise
    lets: HashMap<String, Option<String>>,
}

impl<'a> Env<'a> {
    fn is_param(&self, n: &str) -> bool {
        self.params.iter().any(|(p, _)| p == n)
    }
    fn base_is_arg(&self, base: &Expr) -> bool {
        match base {
            Expr::Ident(n) => self.is_param(n) || matches!(self.lets.get(n), Some(Some(_))),
            _ => false,
        }
    }
    /// The entity TYPE a field-base ident denotes (params + traced copies).
    fn base_entity_type(&self, base: &Expr) -> Option<&str> {
        let Expr::Ident(n) = base else { return None };
        if let Some((_, Ty::Entity(t))) = self.params.iter().find(|(p, _)| p == n) {
            return Some(t);
        }
        if let Some(Some(src)) = self.lets.get(n) {
            if let Some((_, Ty::Entity(t))) = self.params.iter().find(|(p, _)| p == src) {
                return Some(t);
            }
        }
        None
    }
}

fn mk_env<'a>(params: &'a [(String, Ty)], body: &'a [Stmt]) -> Env<'a> {
    // one pass: `let x = <param ident>;` records the copy chain (the only
    // local binding that preserves an entity handle's provenance we track).
    let mut lets = HashMap::new();
    scan_lets(body, params, &mut lets);
    Env { params, lets }
}

fn scan_lets(stmts: &[Stmt], params: &[(String, Ty)], lets: &mut HashMap<String, Option<String>>) {
    for s in stmts {
        let s = s.inner();
        match s {
            Stmt::Let(n, e) => {
                let src = match e {
                    Expr::Ident(src) if params.iter().any(|(p, _)| p == src) => Some(src.clone()),
                    _ => None,
                };
                lets.insert(n.clone(), src);
            }
            Stmt::If(_, a, b) => {
                scan_lets(a, params, lets);
                scan_lets(b, params, lets);
            }
            Stmt::While(_, b) | Stmt::For(_, _, b) | Stmt::ForMask(_, _, _, b)
            | Stmt::State(_, b) => {
                scan_lets(b, params, lets);
            }
            Stmt::TryCatch { body, catch_body, .. } => {
                scan_lets(body, params, lets);
                scan_lets(catch_body, params, lets);
            }
            Stmt::ForNum(_, _, _, b) => scan_lets(b, params, lets),
            Stmt::Switch(_, arms, dflt) => {
                for (_, body) in arms {
                    scan_lets(body, params, lets);
                }
                if let Some(d) = dflt {
                    scan_lets(d, params, lets);
                }
            }
            _ => {}
        }
    }
}

/// Full own-fn scan: statements + exprs.
fn scan_fn(prog: &Program, touch: &TouchNames, fd: &FnDecl) -> Own {
    let mut o = Own::default();
    let env = mk_env(&fd.params, &fd.body);
    scan_stmts(prog, touch, &fd.body, &env, &mut o);
    o
}

fn is_user_fn(prog: &Program, name: &str) -> bool {
    prog.fns.iter().any(|f| f.name == name)
}

/// Entity-typed args at a call site -> derivation flags (true = arg path).
fn call_arg_derivs(prog: &Program, callee: &str, args: &[Expr], env: &Env) -> Vec<bool> {
    match prog.fns.iter().find(|f| f.name == callee) {
        Some(cf) => cf
            .params
            .iter()
            .zip(args)
            .map(|((_, ty), a)| {
                if matches!(ty, Ty::Entity(_)) { env.base_is_arg(a) } else { true }
            })
            .collect(),
        None => Vec::new(),
    }
}

fn scan_stmts(prog: &Program, touch: &TouchNames, stmts: &[Stmt], env: &Env, o: &mut Own) {
    for s in stmts {
        let s = s.inner();
        match s {
            // ---- control flow: fine, recurse ----
            Stmt::Let(_, e) => scan_expr(prog, touch, e, env, o),
            Stmt::If(c, a, b) => {
                scan_expr(prog, touch, c, env, o);
                scan_stmts(prog, touch, a, env, o);
                scan_stmts(prog, touch, b, env, o);
            }
            Stmt::While(c, b) => {
                scan_expr(prog, touch, c, env, o);
                scan_stmts(prog, touch, b, env, o);
            }
            Stmt::For(_, _, b) | Stmt::ForMask(_, _, _, b) | Stmt::State(_, b) => {
                // the loop var is NOT arg-derived; its field reads (walked
                // below with the SAME env) correctly count as non-arg
                scan_stmts(prog, touch, b, env, o);
            }
            Stmt::ForNum(_, a, b, body) => {
                scan_expr(prog, touch, a, env, o);
                scan_expr(prog, touch, b, env, o);
                scan_stmts(prog, touch, body, env, o);
            }
            Stmt::Break | Stmt::Continue | Stmt::Return(None) => {}
            Stmt::Return(Some(e)) => scan_expr(prog, touch, e, env, o),
            Stmt::Switch(scrut, arms, dflt) => {
                scan_expr(prog, touch, scrut, env, o);
                for (_, body) in arms {
                    scan_stmts(prog, touch, body, env, o);
                }
                if let Some(d) = dflt {
                    scan_stmts(prog, touch, d, env, o);
                }
            }
            // ---- the additive store: the ONLY Add-level write ----
            Stmt::Assign(target, op, val) => {
                if !try_additive_store(prog, touch, target, *op, val, env, o) {
                    o.mutify();
                    scan_expr(prog, touch, target, env, o);
                    scan_expr(prog, touch, val, env, o);
                }
            }
            // ---- calls: edge + arg reads ----
            Stmt::CallStmt(name, args) => {
                if is_user_fn(prog, name) {
                    o.calls.push((name.clone(), call_arg_derivs(prog, name, args, env)));
                } else {
                    // stmt-position builtin: the parser makes dedicated
                    // statements for engine verbs; an unknown name here is
                    // not a provable user fn — conservative
                    o.mutify();
                }
                for a in args {
                    scan_expr(prog, touch, a, env, o);
                }
            }
            // ---- everything else with an effect: Mut ----
            Stmt::Spawn(..) | Stmt::Kill(_) | Stmt::Sfx(_) | Stmt::Music(_)
            | Stmt::StopMusic | Stmt::Shake(_) | Stmt::Cam3 { .. } | Stmt::Camera(..)
            | Stmt::MusicVol(_) | Stmt::Save(..) | Stmt::Goto(_)
            | Stmt::Draw(..) | Stmt::DrawText(..) | Stmt::DrawNum(..) | Stmt::DrawNumZ(..)
            | Stmt::Draw3d { .. } | Stmt::Draw3DI { .. } | Stmt::Draw3DIT { .. }
            // v78 STAGED-B: render-plane traffic, outside the sim — same
            // class as every other draw statement
            | Stmt::DrawQ { .. }
            | Stmt::QuatAA { .. } | Stmt::QMul { .. } | Stmt::M4QT { .. }
            | Stmt::RotorMul { .. } | Stmt::RotorPt { .. } | Stmt::RotorNrm { .. }
            | Stmt::M4Mul { .. } | Stmt::SkinV { .. } | Stmt::M4Look { .. }
            | Stmt::PhysReset | Stmt::PhysAddBox { .. } | Stmt::PhysAddSphere { .. }
            | Stmt::PhysAddCapsule { .. } | Stmt::PhysHit { .. } | Stmt::PhysRayHit { .. }
            | Stmt::PhysGravity { .. } | Stmt::PhysSetBodyVel { .. }
            | Stmt::PhysGetBodyPos { .. } | Stmt::PhysGetBodyVel { .. }
            | Stmt::PhysSetBodyAngVel { .. } | Stmt::PhysGetBodyAngVel { .. }
            | Stmt::PhysGetBodyRot { .. } | Stmt::PhysApplyImpulse { .. }
            | Stmt::PhysApplyTorqueImpulse { .. } | Stmt::PhysSetSolver { .. }
            | Stmt::TexSet { .. } | Stmt::MeshTile { .. }
            | Stmt::StrSet(..) | Stmt::StrAppend(..) | Stmt::StrClear(_) | Stmt::StrInt(..)
            | Stmt::AudioReset | Stmt::AudioListener(..) | Stmt::AudioLoad { .. } | Stmt::AudioStop(..)
            | Stmt::AudioGain(..) | Stmt::AudioMix(..)
            | Stmt::LightRadius(..) | Stmt::ShadowPcss(..) | Stmt::ShadowCasters(..)
            | Stmt::Emit(_) | Stmt::MapPut(..) | Stmt::MapDel(..) | Stmt::PSort(..)
            | Stmt::QPush(..) | Stmt::SPush(..) | Stmt::AFill(..) | Stmt::ACopy(..)
            | Stmt::AShuf(..) | Stmt::PoolPush(..) | Stmt::PoolRemove(_)
            | Stmt::Wait(_) | Stmt::GotoState(_) | Stmt::TryCatch { .. }
            | Stmt::CallTable(..) | Stmt::FsmStep(_) => {
                o.mutify();
            }
            // engine services: update()-only by construction; a handler
            // containing one is Mut-class, full stop
            Stmt::SpatScan(..) | Stmt::SpatScanMerged(..) => {
                o.mutify();
            }
            // throw = a side effect (unwinds); At is positional metadata and
            // is fully unwrapped by inner() before this match — defensive
            Stmt::Throw(_) | Stmt::At { .. } => {
                o.mutify();
            }
        }
    }
}

fn scan_expr(prog: &Program, touch: &TouchNames, e: &Expr, env: &Env, o: &mut Own) {
    match e {
        Expr::Spawn(..) => o.mutify(),
        Expr::Call(name, args) => {
            if is_user_fn(prog, name) {
                o.calls.push((name.clone(), call_arg_derivs(prog, name, args, env)));
            } else if !PURE_BUILTINS.contains(&name.as_str()) {
                // mutating builtin (rand, mnext) or unknown name
                o.mutify();
            }
            for a in args {
                scan_expr(prog, touch, a, env, o);
            }
        }
        Expr::Field(base, fname) => {
            if touch.contains(fname) {
                if env.base_is_arg(base) {
                    o.touch_params = true;
                } else {
                    o.touch_nonarg = true;
                }
            }
            scan_expr(prog, touch, base, env, o);
        }
        Expr::Ident(n) => {
            if prog.globals.iter().any(|g| &g.name == n) {
                o.reads_globals.insert(n.clone());
            }
        }
        Expr::Unary(_, a) => scan_expr(prog, touch, a, env, o),
        Expr::Index(a, b) | Expr::Binary(_, a, b) => {
            scan_expr(prog, touch, a, env, o);
            scan_expr(prog, touch, b, env, o);
        }
        Expr::Ternary(c, a, b) => {
            scan_expr(prog, touch, c, env, o);
            scan_expr(prog, touch, a, env, o);
            scan_expr(prog, touch, b, env, o);
        }
        Expr::Intrin(..) => {
            // optimizer-only; cannot appear at this pipeline stage
            o.mutify();
        }
        Expr::IntLit(_) | Expr::FixLit(_) | Expr::F32Lit(_) | Expr::F64Lit(_)
        | Expr::I64Lit(_) | Expr::U64Lit(_) // v54: wide-int literals (leaf nodes)
        | Expr::BoolLit(_) | Expr::Atom(_) => {}
    }
}

/// Is this store exactly `g = g + e` / `g += e` on an integer-family
/// global? On a MATCH: record the RMW, walk `e` (the BASE read is
/// excluded — it is the ring operation itself), and return true so the
/// caller skips the full re-walk. On a MISS: return false (caller marks
/// Mut and walks everything).
fn try_additive_store(
    prog: &Program,
    touch: &TouchNames,
    target: &Expr,
    op: AssignOp,
    val: &Expr,
    env: &Env,
    o: &mut Own,
) -> bool {
    let Expr::Ident(gname) = target else { return false };
    let Some(gd) = prog.globals.iter().find(|g| &g.name == gname) else { return false };
    if !add_family(&gd.ty) { return false; }
    let e: &Expr = match (op, val) {
        (AssignOp::Add, e) => e,
        (AssignOp::Set, Expr::Binary(BinOp::Add, base, e)) => {
            // the base must be exactly the target global (the RMW's own read)
            if matches!(base.as_ref(), Expr::Ident(b) if b == gname) { e } else { return false }
        }
        _ => return false,
    };
    o.rmw_globals.insert(gname.clone());
    // e's reads ALL count as interfering reads (incl. of g: hits = hits + hits)
    scan_expr(prog, touch, e, env, o);
    true
}

/// The whole-table classification: own scans + a monotone call-closure
/// fixpoint (compute_draw_safe's shape), then the phase-2 RMW-read demote.
pub fn classify(prog: &Program, touch: &TouchNames) -> Vec<FnClass> {
    let n = prog.fns.len();
    let mut own: Vec<Own> = prog.fns.iter().map(|f| scan_fn(prog, touch, f)).collect();
    let name_idx: HashMap<&str, usize> =
        prog.fns.iter().enumerate().map(|(i, f)| (f.name.as_str(), i)).collect();

    // ---- fixpoint: join callee data into callers (monotone demotions) ----
    let mut changed = true;
    while changed {
        changed = false;
        let calls: Vec<Vec<(String, Vec<bool>)>> = own.iter().map(|o| o.calls.clone()).collect();
        for i in 0..n {
            let mut cls = own[i].cls;
            let mut reads = own[i].reads_globals.clone();
            let mut rmw = own[i].rmw_globals.clone();
            let mut tp = own[i].touch_params;
            let mut tn = own[i].touch_nonarg;
            for (callee, argd) in &calls[i] {
                let Some(&ci) = name_idx.get(callee.as_str()) else { continue };
                if own[ci].cls.is_some() && own[ci].cls > cls { cls = own[ci].cls; }
                reads.extend(own[ci].reads_globals.iter().cloned());
                rmw.extend(own[ci].rmw_globals.iter().cloned());
                tn = tn || own[ci].touch_nonarg;
                // the callee reads touch via ITS params — those params hold
                // OUR args: arg-path iff every entity-typed arg is derived
                if own[ci].touch_params {
                    if argd.iter().all(|&d| d) {
                        tp = tp || own[ci].touch_params;
                    } else {
                        tn = true;
                    }
                }
            }
            if cls != own[i].cls { own[i].cls = cls; changed = true; }
            if reads != own[i].reads_globals { own[i].reads_globals = reads; changed = true; }
            if rmw != own[i].rmw_globals { own[i].rmw_globals = rmw; changed = true; }
            if tp != own[i].touch_params { own[i].touch_params = tp; changed = true; }
            if tn != own[i].touch_nonarg { own[i].touch_nonarg = tn; changed = true; }
        }
    }

    // ---- phase 2: the RMW-read demote (single pass, conservative) ----
    // An Add fn reading a global that ANY Add fn RMWs is order-sensitive.
    // The RMW's own base read was excluded positionally at the scan. One
    // pass over the snapshot: a demotion may shrink the effective RMW
    // set, but over-demoting is SOUND and documented — the yardstick's
    // `hits = hits + 1` stores never read an RMW'd global.
    let rmw_union: BTreeSet<String> = own.iter()
        .filter(|o| o.own_cls() == Cls::Add)
        .flat_map(|o| o.rmw_globals.iter().cloned())
        .collect();
    for o in own.iter_mut() {
        if o.own_cls() == Cls::Add && o.reads_globals.iter().any(|g| rmw_union.contains(g)) {
            o.mutify();
        }
    }

    own.into_iter().map(|o| FnClass {
        cls: o.own_cls(),
        reads_globals: o.reads_globals,
        rmw_globals: o.rmw_globals,
        touch_params: o.touch_params,
        touch_nonarg: o.touch_nonarg,
    }).collect()
}

/// pos_free(handler, B): the handler's whole call closure performs no
/// store and no spawn-initializer write to an x/y field of entity type B.
/// Unresolvable store bases count as B (conservative — a Field(_, "x"/"y")
/// store through an opaque base could be B).
pub fn pos_free(prog: &Program, handler: &str, b_type: &str) -> bool {
    let Some(hf) = prog.fns.iter().find(|f| f.name == handler) else { return false };
    pos_free_fn(prog, hf, b_type, &mut HashSet::new())
}

fn pos_free_fn(prog: &Program, fd: &FnDecl, b_type: &str, seen: &mut HashSet<String>) -> bool {
    if !seen.insert(fd.name.clone()) { return true; } // cycles: the callee was judged on this path
    let env = mk_env(&fd.params, &fd.body);
    pos_free_stmts(prog, &fd.body, b_type, &env, seen)
}

fn pos_free_stmts(
    prog: &Program,
    stmts: &[Stmt],
    b_type: &str,
    env: &Env,
    seen: &mut HashSet<String>,
) -> bool {
    for s in stmts {
        let s = s.inner();
        match s {
            Stmt::Assign(target, _, _) => {
                if let Expr::Field(base, fname) = target {
                    if fname == "x" || fname == "y" {
                        match env.base_entity_type(base) {
                            Some(t) => {
                                if t == b_type { return false; }
                            }
                            None => return false, // unresolved — could be B
                        }
                    }
                }
            }
            Stmt::Spawn(ty, fields) => {
                if ty == b_type && fields.iter().any(|(f, _)| f == "x" || f == "y") {
                    return false;
                }
            }
            Stmt::CallStmt(name, _) => {
                if let Some(cf) = prog.fns.iter().find(|f| f.name == *name) {
                    if !pos_free_fn(prog, cf, b_type, seen) { return false; }
                }
            }
            Stmt::If(_, a, b) => {
                if !pos_free_stmts(prog, a, b_type, env, seen) { return false; }
                if !pos_free_stmts(prog, b, b_type, env, seen) { return false; }
            }
            Stmt::While(_, b) | Stmt::For(_, _, b) | Stmt::ForMask(_, _, _, b)
            | Stmt::State(_, b) => {
                if !pos_free_stmts(prog, b, b_type, env, seen) { return false; }
            }
            Stmt::ForNum(_, _, _, b) => {
                if !pos_free_stmts(prog, b, b_type, env, seen) { return false; }
            }
            Stmt::Switch(_, arms, dflt) => {
                for (_, body) in arms {
                    if !pos_free_stmts(prog, body, b_type, env, seen) { return false; }
                }
                if let Some(d) = dflt {
                    if !pos_free_stmts(prog, d, b_type, env, seen) { return false; }
                }
            }
            Stmt::TryCatch { body, catch_body, .. } => {
                if !pos_free_stmts(prog, body, b_type, env, seen) { return false; }
                if !pos_free_stmts(prog, catch_body, b_type, env, seen) { return false; }
            }
            Stmt::SpatScan(..) | Stmt::SpatScanMerged(..) => return false,
            _ => {}
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse_prog(src: &str) -> Program {
        let (toks, atoms) = crate::lexer::Lexer::new(src).tokenize().unwrap();
        let mut p = crate::parser::Parser::new(toks, atoms);
        p.parse_program().unwrap()
    }

    fn cls_of(prog: &Program, classes: &[FnClass], name: &str) -> Cls {
        let i = prog.fns.iter().position(|f| f.name == name).unwrap();
        classes[i].cls
    }

    fn touch_none() -> TouchNames { TouchNames::new() }

    #[test]
    fn test_empty_fn_is_pure() {
        let prog = parse_prog("entity A { x: fixed  y: fixed } entity B { x: fixed  y: fixed } fn h(a: A, b: B) { }");
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h"), Cls::Pure);
    }

    #[test]
    fn test_additive_rmw_is_add() {
        let prog = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { hits = hits + 1; }
        "#);
        let classes = classify(&prog, &touch_none());
        let i = prog.fns.iter().position(|f| f.name == "h").unwrap();
        assert_eq!(classes[i].cls, Cls::Add);
        assert!(classes[i].rmw_globals.contains("hits"));
        assert!(!classes[i].reads_globals.contains("hits"), "the RMW base read is excluded");
        assert!(classes[i].merge_ok());
    }

    #[test]
    fn test_compound_add_is_add() {
        let prog = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { hits += 1; }
        "#);
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h"), Cls::Add);
    }

    #[test]
    fn test_double_read_target_is_mut() {
        // hits = hits + hits — the increment reads the target: demoted
        let prog = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { hits = hits + hits; }
        "#);
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h"), Cls::Mut);
    }

    #[test]
    fn test_float_rmw_is_mut() {
        let prog = parse_prog(r#"
            global { f: f32 = 0.0 }
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { f = f + 1.0; }
        "#);
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h"), Cls::Mut);
    }

    #[test]
    fn test_rmw_reader_interference_demotes() {
        // h1: if (hits > 10) hits += 1 — reads hits, RMW'd by h2 -> Mut
        let prog = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn h1(a: A, b: B) { if (hits > 10) { hits = hits + 1; } }
            fn h2(a: A, b: B) { hits = hits + 1; }
        "#);
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h1"), Cls::Mut, "the condition reads a RMW'd global");
        assert_eq!(cls_of(&prog, &classes, "h2"), Cls::Add, "h2's own base read is excluded");
    }

    #[test]
    fn test_reader_of_unrmwed_global_stays_add() {
        let prog = parse_prog(r#"
            global { hits: u16 = 0  level: u16 = 3 }
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { hits = hits + level; }
        "#);
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h"), Cls::Add, "level is read but never RMW'd");
    }

    #[test]
    fn test_kill_spawn_sfx_are_mut() {
        let prog = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed  t: u16 = 0 }
            entity B { x: fixed  y: fixed  t: u16 = 0 }
            sfx #hit { wave: square  freq: 880  sweep: -1200  decay: 8  vol: 9 }
            fn h1(a: A, b: B) { hits = hits + 1; kill b; }
            fn h2(a: A, b: B) { hits = hits + 1; spawn B { t: 1 }; }
            fn h3(a: A, b: B) { hits = hits + 1; sfx(#hit); }
        "#);
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h1"), Cls::Mut);
        assert_eq!(cls_of(&prog, &classes, "h2"), Cls::Mut);
        assert_eq!(cls_of(&prog, &classes, "h3"), Cls::Mut);
    }

    #[test]
    fn test_entity_store_is_mut() {
        let prog = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed  t: u16 = 0 }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { hits = hits + 1; a.t = 5; }
        "#);
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h"), Cls::Mut);
    }

    #[test]
    fn test_call_into_mut_is_mut() {
        let prog = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn bad(a: A, b: B) { kill b; }
            fn h(a: A, b: B) { hits = hits + 1; call bad(a, b); }
        "#);
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h"), Cls::Mut);
    }

    #[test]
    fn test_call_into_add_stays_add() {
        let prog = parse_prog(r#"
            global { hits: u16 = 0  score: u16 = 0 }
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn bump(e: B) { score = score + 1; }
            fn h(a: A, b: B) { hits = hits + 1; call bump(b); }
        "#);
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h"), Cls::Add);
    }

    #[test]
    fn test_rand_is_mut() {
        let prog = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { hits = hits + rand(); }
        "#);
        let classes = classify(&prog, &touch_none());
        assert_eq!(cls_of(&prog, &classes, "h"), Cls::Mut);
    }

    #[test]
    fn test_touch_read_via_arg_is_safe_via_loop_is_not() {
        let touch: TouchNames = ["touch_B_6".to_string()].into_iter().collect();
        // via the a param: safe (Add keeps merge_ok)
        let prog = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed  touch_B_6: u16 = 0 }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { hits = hits + a.touch_B_6; }
        "#);
        let classes = classify(&prog, &touch);
        let i = prog.fns.iter().position(|f| f.name == "h").unwrap();
        assert_eq!(classes[i].cls, Cls::Add);
        assert!(classes[i].merge_ok(), "own-arg touch reads are order-consistent");

        // via a loop var: order-sensitive — merge_ok false
        let prog2 = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed  touch_B_6: u16 = 0 }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) {
                for (e: A) { hits = hits + e.touch_B_6; }
            }
        "#);
        let classes2 = classify(&prog2, &touch);
        let i2 = prog2.fns.iter().position(|f| f.name == "h").unwrap();
        assert!(!classes2[i2].merge_ok(), "loop-var touch reads are order-sensitive");
    }

    #[test]
    fn test_touch_read_via_let_copy_is_arg_path() {
        let touch: TouchNames = ["touch_B_6".to_string()].into_iter().collect();
        let prog = parse_prog(r#"
            global { hits: u16 = 0 }
            entity A { x: fixed  y: fixed  touch_B_6: u16 = 0 }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { let t = a; hits = hits + t.touch_B_6; }
        "#);
        let classes = classify(&prog, &touch);
        let i = prog.fns.iter().position(|f| f.name == "h").unwrap();
        assert!(classes[i].merge_ok(), "let-copy of a param keeps the arg path");
    }

    // ---------------- pos_free ----------------

    #[test]
    fn test_pos_free_basic() {
        let prog = parse_prog(r#"
            entity A { x: fixed  y: fixed  t: u16 = 0 }
            entity B { x: fixed  y: fixed  t: u16 = 0 }
            fn h(a: A, b: B) { a.t = 1; }
        "#);
        assert!(pos_free(&prog, "h", "B"), "writing a.t (A's field) is B-pos-free");
    }

    #[test]
    fn test_pos_free_b_write() {
        let prog = parse_prog(r#"
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed  t: u16 = 0 }
            fn h(a: A, b: B) { b.x = 1; }
        "#);
        assert!(!pos_free(&prog, "h", "B"), "b.x store disqualifies");
    }

    #[test]
    fn test_pos_free_kill_is_fine() {
        let prog = parse_prog(r#"
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed  t: u16 = 0 }
            fn h(a: A, b: B) { kill b; }
        "#);
        assert!(pos_free(&prog, "h", "B"), "kills are covered by the liveness re-check");
    }

    #[test]
    fn test_pos_free_spawn_b_with_xy() {
        let prog = parse_prog(r#"
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed  t: u16 = 0 }
            fn h(a: A, b: B) { spawn B { x: 1.0, y: 2.0 }; }
        "#);
        assert!(!pos_free(&prog, "h", "B"), "spawn x/y inits are observable via slot reuse");
    }

    #[test]
    fn test_pos_free_spawn_b_without_xy() {
        let prog = parse_prog(r#"
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed  t: u16 = 0 }
            fn h(a: A, b: B) { spawn B { t: 9 }; }
        "#);
        assert!(pos_free(&prog, "h", "B"), "a spawn without x/y inits cannot move a candidate");
    }

    #[test]
    fn test_pos_free_spawn_other_type() {
        let prog = parse_prog(r#"
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            entity C { x: fixed  y: fixed }
            fn h(a: A, b: B) { spawn C { x: 1.0, y: 2.0 }; }
        "#);
        assert!(pos_free(&prog, "h", "B"), "C is never a candidate of an A-vs-B scan");
    }

    #[test]
    fn test_pos_free_transitive_helper() {
        let prog = parse_prog(r#"
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed  t: u16 = 0 }
            fn shove(e: B) { e.x = 9; }
            fn h(a: A, b: B) { call shove(b); }
        "#);
        assert!(!pos_free(&prog, "h", "B"), "the helper's param write is B.x");
    }

    #[test]
    fn test_pos_free_loop_write() {
        let prog = parse_prog(r#"
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { for (e: B) { e.x = 0; } }
        "#);
        assert!(!pos_free(&prog, "h", "B"), "loop-var x stores are B writes");
    }

    #[test]
    fn test_pos_free_a_write_is_fine() {
        let prog = parse_prog(r#"
            entity A { x: fixed  y: fixed }
            entity B { x: fixed  y: fixed }
            fn h(a: A, b: B) { a.x = a.x + 10; }
        "#);
        assert!(pos_free(&prog, "h", "B"), "A-position writes are cached per A-walk in both paths");
    }
}
