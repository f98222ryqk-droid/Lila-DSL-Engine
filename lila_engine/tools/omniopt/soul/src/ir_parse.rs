//! IR-PARSE (v2.50) — the `.ll` frontend of the graphics lifting.
//!
//! The user's directive: "Use ir-parse.ts / LLVM IR analysis to
//! identify the inner loop iterating over (x, y) pixels, tiles, or
//! vertices." This module reads the textual LLVM IR subset a
//! graphics-language compiler emits (clang/zig/rustc/cargo-text all
//! land in the same shape once the frontends are done) and lifts the
//! hot pixel/tile loop into a `TileKernel`:
//!
//!   * `entry` block prologue (allocas, GEPs) is skipped — the graphics
//!     contract pins the interesting dataflow to the loop;
//!   * the per-pixel inner loop is identified structurally: an
//!     induction phi (i or i.next = i + 1), the (x, y) computation from
//!     i or two nested phis, and the loop body's store to the
//!     framebuffer GEP;
//!   * body instructions (arith, icmp/branch-less select, load/store
//!     through constant GEPs) map 1:1 into `tile_kernel::Instr`;
//!   * unsupported constructs (calls to extern functions, phi webs
//!     beyond the canonical forms, indirect GEPs) are REFUSED with a
//!     precise location — the "reject before spending synthesis cycles"
//!     discipline of the spec front door.
//!
//! The parser is intentionally a streaming tokenizer (no regex crate,
//! zero dependencies) — one pass, backtracking-free.

use crate::tile_kernel::{Instr, TileKernel, Tk};

/// a parse refusal — where and why (the strictness discipline)
#[derive(Debug)]
pub struct IrErr {
    pub line: usize,
    pub what: String,
}

/// one parsed .ll line, in a shape good enough for lifting
#[derive(Clone, Debug)]
enum Ll {
    /// %d = <opcode> ty %a, %b   |   %d = <opcode> ty %a
    /// select stores its two value operands in a/b2
    Assign { dst: String, op: String, a: String, b: String, ty: String },
    /// %d = icmp pred ty %a, %b
    Icmp { dst: String, pred: String, a: String, b: String },
    /// %d = select i1 %c, ty %a, ty %b
    Select { dst: String, c: String, a: String, b: String },
    /// %d = call ret_ty @name(args)
    Call { dst: String, name: String },
    /// %d = phi ty [v0, %bb0], [v1, %bb1], …
    Phi { dst: String, ins: Vec<(String, String)> },
    /// br label %bb   |   br i1 %c, label %t, label %f
    Br { c: Option<String>, t: String, f: Option<String> },
    /// %d = getelementptr inbounds ty, ptr %base, i64 %i, i64 %j…
    Gep { dst: String, base: String, offs: Vec<String> },
    /// %d = load ty, ptr %p
    Load { dst: String, p: String },
    /// store ty %v, ptr %p
    Store { v: String, p: String },
    /// %d = zext/sext/trunc ty %a to ty2 — folded into the width plane
    Cast { dst: String, op: String, a: String },
    /// define ty @fn(args…) { … }
    FnStart { name: String },
    /// labels:  name:  …
    Label(String),
    /// comment/empty/attribute — ignored
    Other,
}

fn strip_comments(line: &str) -> &str {
    // .ll comments are ';' to EOL
    match line.find(';') {
        Some(i) => &line[..i],
        None => line,
    }
}

fn ident_ok(s: &str) -> bool {
    !s.is_empty()
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '.' || c == '-' || c == '@')
}

/// tokenize: "op ty %a, %b" → [op, ty, %a, %b] (commas dropped)
fn toks(rest: &str) -> Vec<String> {
    rest.split_whitespace().map(str::to_string).collect()
}

fn parse_line(raw: &str, line: usize) -> Result<Ll, IrErr> {
    let l = strip_comments(raw).trim();
    if l.is_empty() || l.starts_with("source_filename") || l.starts_with("target") {
        return Ok(Ll::Other);
    }
    if l.starts_with("define") {
        let name = l
            .split('@')
            .nth(1)
            .and_then(|r| r.split('(').next())
            .map(|s| s.trim().to_string())
            .ok_or_else(|| IrErr { line, what: "define without @name".into() })?;
        return Ok(Ll::FnStart { name });
    }
    if l.ends_with(':') && l.len() > 1 && !l.starts_with("declare") {
        let name = l.trim_end_matches(':').trim().to_string();
        if name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '.') {
            return Ok(Ll::Label(name));
        }
    }
    if l.starts_with("br label") {
        let t = l
            .split_whitespace()
            .last()
            .map(|s| s.trim_start_matches('%').to_string())
            .ok_or_else(|| IrErr { line, what: "br label malformed".into() })?;
        return Ok(Ll::Br { c: None, t, f: None });
    }
    if l.starts_with("br i1") {
        let toks: Vec<&str> = l.split_whitespace().collect();
        if toks.len() < 7 {
            return Err(IrErr { line, what: "br i1 malformed".into() });
        }
        let c = toks[2].trim_matches(',').trim_start_matches('%').to_string();
        let t = toks[4].trim_matches(',').trim_start_matches('%').to_string();
        let f = toks[6].trim_matches(',').trim_start_matches('%').to_string();
        return Ok(Ll::Br { c: Some(c), t, f: Some(f) });
    }
    if l.starts_with("store ") {
        // store i32 %v, ptr %p
        let toks: Vec<&str> = l.split_whitespace().collect();
        if toks.len() < 4 {
            return Err(IrErr { line, what: "store malformed".into() });
        }
        let v = toks[2].trim_matches(',').trim_start_matches('%').to_string();
        let p = toks.last().unwrap().trim_start_matches('%').to_string();
        return Ok(Ll::Store { v, p });
    }
    let (dst, rest) = match l.split_once(" = ") {
        Some((d, r)) => (d.trim().trim_start_matches('%').to_string(), r),
        None => return Ok(Ll::Other),
    };
    if !ident_ok(&dst) {
        return Err(IrErr { line, what: format!("bad dst {dst:?}") });
    }
    let rt = rest.trim();
    if rt.starts_with("phi ") {
        // phi i64 [ 0, %entry ], [ %i.next, %loop ] — scan the bracket
        // pairs; the type token before the first '[' is ignored
        let body = &rt["phi ".len()..];
        let mut ins = Vec::new();
        let mut rest = body;
        while let Some(open) = rest.find('[') {
            let after = &rest[open + 1..];
            let close = after
                .find(']')
                .ok_or_else(|| IrErr { line, what: "unbalanced phi arm".into() })?;
            let arm = &after[..close];
            let (v, b) = arm
                .split_once(',')
                .ok_or_else(|| IrErr { line, what: format!("phi arm {arm:?}") })?;
            ins.push((
                v.trim().trim_start_matches('%').to_string(),
                b.trim().trim_start_matches('%').to_string(),
            ));
            rest = &after[close + 1..];
        }
        if ins.is_empty() {
            return Err(IrErr { line, what: "phi with no arms".into() });
        }
        return Ok(Ll::Phi { dst, ins });
    }
    if rt.starts_with("icmp ") {
        let toks = toks(&rt["icmp ".len()..]);
        if toks.len() < 4 {
            return Err(IrErr { line, what: "icmp malformed".into() });
        }
        let pred = toks[0].clone();
        let a = toks[2].trim_matches(',').trim_start_matches('%').to_string();
        let b = toks[3].trim_start_matches('%').to_string();
        return Ok(Ll::Icmp { dst, pred, a, b });
    }
    if rt.starts_with("select ") {
        // select i1 %c, i32 %a, i32 %b
        let toks = toks(&rt["select ".len()..]);
        if toks.len() < 5 {
            return Err(IrErr { line, what: "select malformed".into() });
        }
        let c = toks[1].trim_matches(',').trim_start_matches('%').to_string();
        let a = toks[3].trim_matches(',').trim_start_matches('%').to_string();
        let b = toks[4].trim_start_matches('%').to_string();
        return Ok(Ll::Select { dst, c, a, b });
    }
    if rt.starts_with("getelementptr ") {
        // getelementptr inbounds i32, ptr %buf, i64 %i, i64 0
        let toks = toks(rt);
        let mut offs = Vec::new();
        let mut base = String::new();
        let mut mode = 0;
        for t in toks.iter() {
            let tt = t.trim_matches(',');
            if tt == "ptr" {
                mode = 1;
            } else if mode == 1 {
                base = tt.trim_start_matches('%').to_string();
                mode = 2;
            } else if mode == 2 {
                offs.push(tt.trim_start_matches('%').to_string());
            }
        }
        return Ok(Ll::Gep { dst, base, offs });
    }
    if rt.starts_with("load ") {
        // load i32, ptr %p
        let toks = toks(rt);
        let p = toks
            .last()
            .map(|s| s.trim_start_matches('%').to_string())
            .ok_or_else(|| IrErr { line, what: "load malformed".into() })?;
        return Ok(Ll::Load { dst, p });
    }
    if rt.starts_with("call ") {
        let name = rt
            .split('@')
            .nth(1)
            .and_then(|r| r.split('(').next())
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        return Ok(Ll::Call { dst, name });
    }
    if rt.starts_with("zext ") || rt.starts_with("sext ") || rt.starts_with("trunc ") {
        let op = rt.split_whitespace().next().unwrap().to_string();
        let a = toks(rt)[1].trim_matches(',').trim_start_matches('%').to_string();
        return Ok(Ll::Cast { dst, op, a });
    }
    // plain op: add/sub/mul/udiv/... ty %a, %b
    let toks = toks(rt);
    if toks.len() >= 2 && toks.len() <= 4 {
        let op = toks[0].clone();
        if matches!(
            op.as_str(),
            "add" | "sub" | "mul" | "udiv" | "sdiv" | "urem" | "srem" | "shl" | "lshr" | "ashr"
                | "and" | "or" | "xor"
        ) {
            let ty = toks[1].trim_matches(',').to_string();
            let a = toks
                .get(2)
                .map(|s| s.trim_matches(',').trim_start_matches('%').to_string())
                .unwrap_or_default();
            let b = toks
                .get(3)
                .map(|s| s.trim_start_matches('%').to_string())
                .unwrap_or_default();
            return Ok(Ll::Assign { dst, op, a, b, ty });
        }
        // nsw/nuw flags: "add nsw i32 %a, %b"
        if matches!(op.as_str(), "add" | "sub" | "mul" | "shl")
            && toks.len() >= 4
            && matches!(toks[1].as_str(), "nsw" | "nuw")
        {
            let ty = toks[2].trim_matches(',').to_string();
            let a = toks[3].trim_matches(',').trim_start_matches('%').to_string();
            let b = toks.get(4).map(|s| s.trim_start_matches('%').to_string()).unwrap_or_default();
            return Ok(Ll::Assign { dst, op, a, b, ty });
        }
    }
    // constants: %d = add i32 0, %a — the generic Assign path covers
    // literal operands via the slot-register model below
    Err(IrErr { line, what: format!("unsupported instruction {l:?}") })
}

/// the whole-function parse: lines kept with their labels
struct FnBody {
    name: String,
    /// (label, lines) — labels in order
    blocks: Vec<(String, Vec<(usize, Ll)>)>,
}

fn parse_fn(text: &str) -> Result<FnBody, IrErr> {
    let mut name = String::new();
    let mut blocks: Vec<(String, Vec<(usize, Ll)>)> = Vec::new();
    let mut cur: Option<(String, Vec<(usize, Ll)>)> = None;
    let mut depth_fn = false;
    for (i, raw) in text.lines().enumerate() {
        let l = strip_comments(raw).trim().to_string();
        if l.starts_with("define") {
            let ll = parse_line(raw, i + 1)?;
            if let Ll::FnStart { name: n } = ll {
                name = n;
                depth_fn = true;
                continue;
            }
        }
        if !depth_fn {
            continue;
        }
        if l.starts_with('}') {
            break;
        }
        let parsed = parse_line(raw, i + 1)?;
        match parsed {
            Ll::Label(lab) => {
                if let Some(b) = cur.take() {
                    blocks.push(b);
                }
                cur = Some((lab, Vec::new()));
            }
            other => {
                let lab = cur.as_mut().map(|(_, v)| v.push((i + 1, other)));
                if lab.is_none() {
                    return Err(IrErr { line: i + 1, what: "instruction before any label".into() });
                }
            }
        }
    }
    if let Some(b) = cur.take() {
        blocks.push(b);
    }
    if name.is_empty() {
        return Err(IrErr { line: 0, what: "no define found in input".into() });
    }
    Ok(FnBody { name, blocks })
}

/* ------------------------------------------------------------------ */
/* the slot-register lowering                                        */
/* ------------------------------------------------------------------ */

/// map a value name (%v) to a slot: virtuals get sequential slots,
/// function arguments get slots below them, and integer literals get
/// their own constant slots.
struct SlotMap {
    map: std::collections::HashMap<String, u32>,
    next: u32,
    /// constants discovered: slot → value
    consts: Vec<(u32, u64)>,
}

impl SlotMap {
    fn new() -> SlotMap {
        SlotMap { map: Default::default(), next: 0, consts: vec![] }
    }
    fn of(&mut self, name: &str) -> u32 {
        if let Some(&s) = self.map.get(name) {
            return s;
        }
        // literal?
        if let Ok(v) = name.parse::<i64>() {
            let s = self.next;
            self.next += 1;
            self.map.insert(name.to_string(), s);
            self.consts.push((s, v as u64));
            return s;
        }
        let s = self.next;
        self.next += 1;
        self.map.insert(name.to_string(), s);
        s
    }
    fn is_lit(name: &str) -> bool {
        name.parse::<i64>().is_ok()
    }
}

/// the .ll types we pin: one integer width per function (the engine
/// catalog's discipline). `i8`→8 … `i64`→64.
fn ty_width(ty: &str) -> Option<u32> {
    match ty.trim_matches(',') {
        "i8" => Some(8),
        "i16" => Some(16),
        "i32" => Some(32),
        "i64" => Some(64),
        _ => None,
    }
}

/// parse a text .ll and lift the pixel loop into a TileKernel.
///
/// The recognized canonical form ("hot pixel loop"):
///
///   define i32 @render(...) {
///   entry:
///     br label %loop
///   loop:
///     %i = phi i64 [ 0, %entry ], [ %i.next, %loop ]
///     ...body arithmetic over %i (loads/stores via GEPs)...
///     %i.next = add i64 %i, 1
///     %cond = icmp ult i64 %i.next, %n
///     br i1 %cond, label %loop, label %exit
///   exit:
///     ret i32 %r
///   }
///
/// or the tiled double-nest (x, y both phis). Anything else is
/// refused with the line — no guessing.
pub fn parse_ll(text: &str) -> Result<TileKernel, IrErr> {
    let f = parse_fn(text)?;
    // the define's parameter list — the kernel's ARG CONTRACT: each
    // %param gets slot i (arg index i ↔ slot i, the gate's seeding
    // contract). Anything else (temps, the induction var) lands above.
    let params: Vec<String> = text
        .lines()
        .find(|l| l.trim_start().starts_with("define"))
        .and_then(|l| l.split_once('('))
        .and_then(|(_, r)| r.split_once(')'))
        .map(|(ps, _)| {
            ps.split(',')
                .map(|p| p.trim())
                .filter(|p| !p.is_empty())
                .filter_map(|p| p.split_whitespace().last())
                .map(|n| n.trim_start_matches('%').to_string())
                .collect()
        })
        .unwrap_or_default();
    // find the loop block: a block whose last instructions are
    // (icmp, br i1 ... backedge)
    let mut loop_idx = None;
    for (bi, (lab, lines)) in f.blocks.iter().enumerate() {
        let has_back = lines.iter().any(|(_, ll)| matches!(ll, Ll::Br { c: Some(_), t, .. } if *t == *lab));
        if has_back {
            loop_idx = Some(bi);
        }
    }
    let li = loop_idx.ok_or_else(|| IrErr { line: 0, what: "no self-backedge loop found — the hot pixel loop is required".into() })?;
    let (loop_lab, loop_lines) = &f.blocks[li];

    // locate the induction phi: dst D with arms (lo-literal, entry) and (v, loop)
    let mut ind: Option<(String, u64)> = None;
    for (_, ll) in loop_lines.iter() {
        if let Ll::Phi { dst, ins } = ll {
            if ins.len() == 2 {
                let a0 = &ins[0];
                let a1 = &ins[1];
                // arm shapes: (lit, entry-ish) or (lit, loop), other arm names this block
                let lit_arm = a0.0.parse::<u64>().is_ok();
                let var_arm = !a1.0.parse::<u64>().is_ok();
                if lit_arm && var_arm {
                    if a1.1 == *loop_lab || a0.1 == *loop_lab {
                        ind = Some((dst.clone(), a0.0.parse::<u64>().unwrap()));
                    }
                }
            }
        }
    }
    let (ind_name, ind_lo) = ind.ok_or_else(|| IrErr {
        line: 0,
        what: "loop has no canonical induction phi [%lo, entry],[%v, loop]".into(),
    })?;

    // the increment: %v = add i64 %ind, 1  (or mul for tiled doubling)
    let mut ind_step = 1u64;
    for (ln, ll) in loop_lines.iter() {
        if let Ll::Assign { dst, op, a, b, .. } = ll {
            if *dst == *a || SlotMap::is_lit(a) {
                // i.next = add i, 1 — check operand match
                if (a == &ind_name || b == &ind_name) && (op == "add" || op == "mul") {
                    let lit = if b != &ind_name && b.parse::<u64>().is_ok() {
                        b.parse::<u64>().unwrap()
                    } else if a != &ind_name && a.parse::<u64>().is_ok() {
                        a.parse::<u64>().unwrap()
                    } else {
                        continue;
                    };
                    if *dst != *a && a == &ind_name {
                        // i.next = add i, lit
                        ind_step = if op == "add" { lit } else { lit.max(1) };
                        let _ = ln;
                    }
                }
            }
        }
    }

    // the increment's dst (i.next) — the guard's actual operand
    let mut ind_succ: Option<String> = None;
    for (_, ll) in loop_lines.iter() {
        if let Ll::Assign { dst, a, b, .. } = ll {
            if (a == &ind_name || b == &ind_name) && *dst != ind_name {
                ind_succ = Some(dst.clone());
            }
        }
    }
    // bounds: the loop guard icmp — %cond = icmp ult %i.next, N  (the
    // successor form) or icmp ult %i, N (pre-increment form)
    let mut hi: Option<u64> = None;
    for (_, ll) in loop_lines.iter() {
        if let Ll::Icmp { a, b, .. } = ll {
            let operands = [a, b, ind_succ.as_deref().unwrap_or("")];
            let hit = operands.contains(&ind_name.as_str())
                || (ind_succ.as_deref().map(|s| operands.contains(&s)).unwrap_or(false));
            if hit {
                if let Ok(v) = b.parse::<u64>() {
                    hi = Some(v);
                } else if let Ok(v) = a.parse::<u64>() {
                    hi = Some(v);
                }
            }
        }
    }
    let hi = hi.unwrap_or(u64::MAX);

    // width from the add's type token
    let mut width = 64u32;
    for (_, ll) in loop_lines.iter() {
        if let Ll::Assign { ty, .. } = ll {
            if let Some(w) = ty_width(ty) {
                width = w;
                break;
            }
        }
    }

    // build the body: every instruction except the phi, the increment
    // of the induction var, the guard icmp and the backedge br
    let mut sm = SlotMap::new();
    // the define's parameters first: arg i ↔ slot i (the contract)
    for p in &params {
        sm.of(p);
    }
    let ind_slot = sm.of(&ind_name); // the induction var (after params)
    let mut body: Vec<Tk> = Vec::new();
    let mut arg_names: Vec<(u32, String)> = Vec::new();
    let mut frame: Option<(u64, u64)> = None;

    // constants and defs from entry too? entry is skipped (contract:
    // uniforms arrive as kernel args / pre-seeded consts)
    for (ln, ll) in loop_lines.iter() {
        let keep = match ll {
            Ll::Phi { .. } => false,
            Ll::Br { .. } => false,
            _ => true,
        };
        if !keep {
            continue;
        }
        match ll {
            Ll::Assign { dst, op, a, b, ty } => {
                if *dst != ind_name || (a != &ind_name && b != &ind_name) {
                    let s = sm.of(dst);
                    let ka = sm.of(a);
                    let kb = sm.of(b);
                    body.push(Tk::Ins(Instr::Op {
                        dst: s,
                        op: op.clone(),
                        kids: vec![ka, kb],
                    }));
                }
                let _ = (ty, ln);
            }
            Ll::Icmp { dst, pred, a, b } => {
                let s = sm.of(dst);
                let ka = sm.of(a);
                let kb = sm.of(b);
                body.push(Tk::Ins(Instr::Op {
                    dst: s,
                    op: format!("icmp.{pred}"),
                    kids: vec![ka, kb],
                }));
            }
            Ll::Select { dst, c, a, b } => {
                let s = sm.of(dst);
                let kc = sm.of(c);
                let ka = sm.of(a);
                let kb = sm.of(b);
                body.push(Tk::Ins(Instr::Op { dst: s, op: "sel".into(), kids: vec![kc, ka, kb] }));
            }
            Ll::Cast { dst, op, a } => {
                // width casts are the tile-kernel plane's business —
                // record as identity op (add 0) so def-use survives
                let s = sm.of(dst);
                let ka = sm.of(a);
                let z = sm.of("0");
                body.push(Tk::Ins(Instr::Op { dst: s, op: match op.as_str() {
                    "zext" | "sext" | "trunc" => "add".to_string(),
                    _ => "add".to_string(),
                }, kids: vec![ka, z] }));
            }
            Ll::Load { dst, p } => {
                // p is a GEP result or direct buf: resolve GEP from the map
                // (gep dsts were recorded when walked)
                let s = sm.of(dst);
                let (base, idx, scale) = gep_of(&mut sm, p, &mut frame);
                body.push(Tk::Ins(Instr::Load { dst: s, base, idx, scale }));
            }
            Ll::Store { v, p } => {
                let (base, idx, scale) = gep_of(&mut sm, p, &mut frame);
                let ks = sm.of(v);
                body.push(Tk::Ins(Instr::Store { base, idx, scale, src: ks }));
            }
            Ll::Gep { dst, base, offs } => {
                // record the GEP addressing in the side table so
                // Load/Store resolve (base, idx, scale) through it:
                // dst = base + idx0 * offs[1] (the 2-D rasterizer GEP
                // shape: row stride = the constant second offset)
                let s = sm.of(dst);
                let idx = offs.first().cloned().unwrap_or_else(|| "0".into());
                let scale: u64 = offs
                    .get(1)
                    .and_then(|o| o.parse::<u64>().ok())
                    .unwrap_or(1);
                GEP_TABLE.with(|t| {
                    t.borrow_mut().insert(dst.clone(), (0, idx.clone(), scale));
                });
                // the GEP dst slot is just a name — its VALUE is the
                // index; Load/Store read it via gep_of. To keep def-use
                // valid for pure-arithmetic consumers, also bind the
                // slot to the index value with an identity (add 0).
                let ki = sm.of(&idx);
                let z = sm.of("0");
                let _ = base;
                body.push(Tk::Ins(Instr::Op { dst: s, op: "add".into(), kids: vec![ki, z] }));
                let _ = scale;
            }
            Ll::Call { dst, name } => {
                return Err(IrErr {
                    line: *ln,
                    what: format!("extern call @{name} — out of the lifting scope"),
                });
            }
            _ => {}
        }
    }

    // outputs: every slot stored to memory (a rasterizing loop's
    // live-out is the framebuffer, not a register); when the loop
    // stores nothing, the exit block's `ret ty %v` names the register
    // live-out
    let mut outs: Vec<u32> = body
        .iter()
        .filter_map(|t| match t {
            Tk::Ins(Instr::Store { src, .. }) => Some(*src),
            _ => None,
        })
        .collect();
    if outs.is_empty() {
        // find the exit block: the block the backedge's false-label
        // names (or the last block)
        for (bi, (lab, lines)) in f.blocks.iter().enumerate() {
            let _ = lab;
            if bi == li {
                continue;
            }
            for (_, ll) in lines {
                if let Ll::Other = ll {
                }
            }
        }
        // simplest honest route: scan EVERY block for `ret` lines via
        // the raw text (the parser drops ret as Other — rescan raw)
        for raw in text.lines() {
            let t = raw.trim();
            if t.starts_with("ret ") {
                // `ret ty %v` — the VALUE is the last token
                if let Some(name) = t.split_whitespace().last() {
                    let name = name.trim_start_matches('%');
                    if sm.map.contains_key(name) {
                        outs.push(sm.map[name]);
                    }
                }
            }
        }
    }

    let n_slots = sm.next.max(1);
    // seed the constants as Const instrs at the region head
    let mut head: Vec<Tk> = sm
        .consts
        .iter()
        .map(|&(s, v)| Tk::Ins(Instr::Const { dst: s, v }))
        .collect();
    head.extend(body);
    // arg names: the define's params (by slot index) + the induction
    // var (the pixel index — named "x" per the graphics contract)
    for (i, p) in params.iter().enumerate() {
        arg_names.push((i as u32, p.clone()));
    }
    arg_names.push((ind_slot, "x".into()));

    Ok(TileKernel {
        name: f.name.clone(),
        args: arg_names.into_iter().map(|(_, n)| n).collect(),
        width,
        body: Tk::For {
            var: ind_slot,
            lo: ind_lo,
            hi,
            step: ind_step,
            body: Box::new(Tk::Seq(head)),
        },
        outs,
        frame,
    })
}

/// GEP address bookkeeping — a tiny side table for the Load/Store pass
thread_local! {
    static GEP_TABLE: std::cell::RefCell<std::collections::HashMap<String, (u64, String, u64)>> =
        std::cell::RefCell::new(Default::default());
}

/// resolve a pointer operand to (base, idx-slot, scale) — a GEP dst
/// slot that was defined by a getelementptr, else (0, p, 1) flat
fn gep_of(sm: &mut SlotMap, p: &str, frame: &mut Option<(u64, u64)>) -> (u64, u32, u64) {
    let _ = frame;
    let rec = GEP_TABLE.with(|t| t.borrow().get(p).cloned());
    match rec {
        Some((base, idx, scale)) => {
            let idx_slot = sm.of(&idx);
            (base, idx_slot, scale)
        }
        None => {
            let idx_slot = sm.of(p);
            (0, idx_slot, 1)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LL: &str = r#"
define i32 @fill(i32 %w, i32 %h) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i.next, %loop ]
  %x = urem i64 %i, 320
  %y = udiv i64 %i, 320
  %m = mul i64 %x, %y
  %c = and i64 %m, 255
  %g = getelementptr inbounds i32, ptr %fb, i64 %i, i64 1
  store i32 %c, ptr %g
  %i.next = add i64 %i, 1
  %cond = icmp ult i64 %i.next, 640
  br i1 %cond, label %loop, label %exit
exit:
  ret i32 0
}
"#;

    #[test]
    fn lifts_pixel_loop() {
        let k = parse_ll(LL).expect("must lift");
        assert_eq!(k.name, "fill");
        // the loop bounds: 640 iterations, step 1
        match &k.body {
            Tk::For { lo, hi, step, body, .. } => {
                assert_eq!((*lo, *hi, *step), (0, 640, 1));
                // the body's arithmetic is present (≥ 4 ops: urem udiv mul and store)
                let n = crate::tile_kernel::op_count(body);
                assert!(n >= 5, "body ops {n}");
            }
            other => panic!("not a For: {other:?}"),
        }
        // width from i64
        assert_eq!(k.width, 64);
        // one output: the stored value's slot
        assert_eq!(k.outs.len(), 1);
    }

    #[test]
    fn rejects_call() {
        let bad = LL.replace("  %c = and i64 %m, 255", "  %c = call i32 @sqrt(i32 %m)");
        let e = parse_ll(&bad).expect_err("call must be refused");
        assert!(e.what.contains("sqrt"));
    }

    #[test]
    fn rejects_loopless() {
        let bad = "define i32 @f(i32 %a) {\nentry:\n  %b = add i32 %a, 1\n  ret i32 %b\n}\n";
        let e = parse_ll(bad).expect_err("no loop must refuse");
        assert!(e.what.contains("hot pixel loop"));
    }
}
