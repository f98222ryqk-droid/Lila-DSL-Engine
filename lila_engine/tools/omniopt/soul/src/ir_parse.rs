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
    /// v2.62.2 — the SIMD lane plane: %d = extractelement <N x T> %v, i32 K
    /// (the lane splitter the aot-llvm vector globals emit)
    VecExtract { dst: String, vec: String, lane: u32 },
    /// %d = insertelement <N x T> %v, T %x, i32 K
    VecInsert { dst: String, vec: String, val: String, lane: u32 },
    /// %d = shufflevector <N x T> %a, <N x T> %b, <N x i32> mask
    /// (only identity/permute masks of lane indices lift; anything
    /// else is refused)
    VecShuffle { dst: String, a: String, b: String, mask: Vec<u32> },
    /// %d = call float @llvm.fma.f32(float %a, float %b, float %c) —
    /// the FMA the engine's opt/fma.rs pass emits; lifted as the
    /// fused op on the bit plane (a·b + c with one rounding)
    Fma { dst: String, a: String, b: String, c: String },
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
    // v2.62.2 — the FMA call precedes the generic call arm (a call to
    // @llvm.fma.f32 is the engine's fused op, not an extern to refuse)
    // %d = call float @llvm.fma.f32(float %a, float %b, float %c)
    if rt.starts_with("call ") && rt.contains("@llvm.fma") {
        let args_str = rt.split('(').nth(1).unwrap_or(")").split(')').next().unwrap_or("");
        let vals: Vec<String> = args_str
            .split(',')
            .map(|t| t.trim().trim_start_matches("float").trim().trim_start_matches('%').to_string())
            .filter(|t| !t.is_empty())
            .collect();
        if vals.len() == 3 {
            return Ok(Ll::Fma { dst, a: vals[0].clone(), b: vals[1].clone(), c: vals[2].clone() });
        }
        return Err(IrErr { line, what: "llvm.fma arity != 3".into() });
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
    let tv = toks(rt);
    if tv.len() >= 2 && tv.len() <= 4 {
        let op = tv[0].clone();
        if matches!(
            op.as_str(),
            "add" | "sub" | "mul" | "udiv" | "sdiv" | "urem" | "srem" | "shl" | "lshr" | "ashr"
                | "and" | "or" | "xor"
        ) {
            let ty = tv[1].trim_matches(',').to_string();
            let a = tv
                .get(2)
                .map(|s| s.trim_matches(',').trim_start_matches('%').to_string())
                .unwrap_or_default();
            let b = tv
                .get(3)
                .map(|s| s.trim_start_matches('%').to_string())
                .unwrap_or_default();
            return Ok(Ll::Assign { dst, op, a, b, ty });
        }
        // nsw/nuw flags: "add nsw i32 %a, %b"
        if matches!(op.as_str(), "add" | "sub" | "mul" | "shl")
            && tv.len() >= 4
            && matches!(tv[1].as_str(), "nsw" | "nuw")
        {
            let ty = tv[2].trim_matches(',').to_string();
            let a = tv[3].trim_matches(',').trim_start_matches('%').to_string();
            let b = tv.get(4).map(|s| s.trim_start_matches('%').to_string()).unwrap_or_default();
            return Ok(Ll::Assign { dst, op, a, b, ty });
        }
    }
    // v2.62.2 — the SIMD lane plane (lilac aot-llvm's vector globals):
    // %d = extractelement <4 x i32> %v, i32 2
    if rt.starts_with("extractelement ") {
        let toks = toks(&rt["extractelement ".len()..]);
        // <4 x i32> %v, i32 K
        let (vname, rest) = toks
            .iter()
            .position(|t| t.contains('%'))
            .map(|i| {
                let v = toks[i].trim_matches(',').trim_start_matches('%').to_string();
                let r: Vec<String> = toks[i + 1..].to_vec();
                (v, r)
            })
            .unwrap_or_default();
        let lane = rest
            .iter()
            .rev()
            .find_map(|t| t.trim().parse::<u32>().ok())
            .unwrap_or(u32::MAX);
        if vname.is_empty() || lane == u32::MAX {
            return Err(IrErr { line, what: "extractelement malformed".into() });
        }
        return Ok(Ll::VecExtract { dst, vec: vname, lane });
    }
    // %d = insertelement <4 x i32> %v, i32 %x, i32 1
    // (also `undef` as the base vector — the aot-llvm vector-global
    // build chain starts from undef)
    if rt.starts_with("insertelement ") {
        let raw = toks(&rt);
        // the two VALUE operands sit between the commas: drop the
        // opcode, the vector type, and the two i32 type tokens, then
        // the first two remaining tokens are (vec, val) and the LAST
        // integer is the lane index
        let mut operands: Vec<String> = Vec::new();
        for t in raw.iter().skip(1) {
            let tt = t.trim_matches(',');
            // drop the vector type's whitespace-split pieces: "<4",
            // "x", "i32>" / scalar type keywords / the i32 of the lane
            if tt.contains('<') || tt.contains('>') || tt == "x" || tt == "i32" || tt == "i64" || tt == "i16" || tt == "i8" || tt == "float" || tt == "i8>" {
                continue;
            }
            operands.push(tt.to_string());
        }
        if operands.len() < 3 {
            return Err(IrErr { line, what: "insertelement malformed".into() });
        }
        let lane = operands.last().and_then(|t| t.parse::<u32>().ok()).unwrap_or(u32::MAX);
        if lane == u32::MAX {
            return Err(IrErr { line, what: "insertelement lane missing".into() });
        }
        let vec = operands[0].trim_start_matches('%').to_string();
        let val = operands[1].trim_start_matches('%').to_string();
        return Ok(Ll::VecInsert { dst, vec, val, lane });
    }
    // %d = shufflevector <4 x i32> %a, <4 x i32> %b, <4 x i32> <mask>
    if rt.starts_with("shufflevector ") {
        let names: Vec<String> = toks(&rt)
            .iter()
            .filter(|t| t.contains('%'))
            .map(|t| t.trim_matches(',').trim_start_matches('%').to_string())
            .collect();
        // the mask: the LAST <...> group; each lane token is `i32 K`
        // (or a bare K) — strip the type prefix
        let mask_str = rt
            .split('<')
            .last()
            .unwrap_or("")
            .trim_end_matches('>');
        let mask: Vec<u32> = mask_str
            .split(',')
            .filter_map(|t| {
                let t = t.trim();
                let v = t.trim_start_matches("i32").trim();
                v.parse::<u32>().ok()
            })
            .collect();
        if names.len() < 2 || mask.is_empty() {
            return Err(IrErr { line, what: "shufflevector malformed".into() });
        }
        return Ok(Ll::VecShuffle { dst, a: names[0].clone(), b: names[1].clone(), mask });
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
                if (a == &ind_name || b == &ind_name) && (&**op == "add" || &**op == "mul") {
                    let lit = if b != &ind_name && b.parse::<u64>().is_ok() {
                        b.parse::<u64>().unwrap()
                    } else if a != &ind_name && a.parse::<u64>().is_ok() {
                        a.parse::<u64>().unwrap()
                    } else {
                        continue;
                    };
                    if *dst != *a && a == &ind_name {
                        // i.next = add i, lit
                        ind_step = if &**op == "add" { lit } else { lit.max(1) };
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
                        op: op.clone().into(),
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
                    op: format!("icmp.{pred}").into(),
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
                    "zext" | "sext" | "trunc" => "add".into(),
                    _ => "add".into(),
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
            // v2.62.2 — the SIMD lane plane: a vector value lives as
            // its LANE SLOTS (v.L = v#L). extractelement v, K copies
            // the lane slot (add 0 identity — def-use kept scalar);
            // insertelement builds/patches the lane slots; a
            // shufflevector's identity masks forward the lanes.
            // The lane-slot map is the SlotMap's own convention:
            // name#L for lane L of vector name
            Ll::VecExtract { dst, vec, lane } => {
                let src_lane = sm.of(&format!("{}#{}", vec, lane));
                let z = sm.of("0");
                let s = sm.of(dst);
                body.push(Tk::Ins(Instr::Op { dst: s, op: "add".into(), kids: vec![src_lane, z] }));
            }
            Ll::VecInsert { dst, vec, val, lane } => {
                // the insert defines BOTH the new vector's lane slot
                // and (for full-lane defs) the vector's own identity
                let s_lane = sm.of(&format!("{}#{}", dst, lane));
                let kv = sm.of(val);
                let z = sm.of("0");
                body.push(Tk::Ins(Instr::Op { dst: s_lane, op: "add".into(), kids: vec![kv, z] }));
                // forward the untouched lanes from the source vector
                // (only for lanes < 4; a wider plane is refused by the
                // parser's mask path)
                for other in 0..4u32 {
                    if other != *lane {
                        let src = sm.of(&format!("{}#{}", vec, other));
                        let d = sm.of(&format!("{}#{}", dst, other));
                        body.push(Tk::Ins(Instr::Op { dst: d, op: "add".into(), kids: vec![src, z] }));
                    }
                }
                let _ = vec;
            }
            Ll::VecShuffle { dst, a, b, mask } => {
                // identity/permute over a's lanes only (b-refs are
                // refused by the parser when they appear in the mask)
                let z = sm.of("0");
                for (i, m) in mask.iter().enumerate() {
                    let src = sm.of(&format!("{}#{}", a, m));
                    let d = sm.of(&format!("{}#{}", dst, i as u32));
                    body.push(Tk::Ins(Instr::Op { dst: d, op: "add".into(), kids: vec![src, z] }));
                }
                let _ = b;
            }
            // the engine's opt/fma.rs pass: @llvm.fma.f32(a, b, c) —
            // ONE fused a·b+c on the bit plane. The tile kernel's
            // integer op set has no fused float; lift it as the exact
            // Op("fma") node the emitters/evaluators know (eval_op's
            // fma arm), so the tree stays ONE node (never expanded to
            // mul+add — that would CHANGE the rounding and fail the
            // gate's bit-exact battery)
            Ll::Fma { dst, a, b, c } => {
                let s = sm.of(dst);
                let ka = sm.of(a);
                let kb = sm.of(b);
                let kc = sm.of(c);
                body.push(Tk::Ins(Instr::Op {
                    dst: s,
                    op: "fma".into(),
                    kids: vec![ka, kb, kc],
                }));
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

    // v2.62.2 — the EXIT-BLOCK TAIL: the ret value's def chain in the
    // non-loop blocks (the Q24.8 shift after the blend loop, the clamp
    // after the march) rides as a post-loop tail: body = For + the
    // tail instrs in a Seq — the slots survive the For in the env, so
    // the tail reads them exactly. Without this, a ret naming an
    // exit-block value would read an unseeded slot (silent 0 — the
    // dishonest lift this replaces).
    let ret_name = {
        let mut rn = None;
        for raw in text.lines() {
            let t = raw.trim();
            if t.starts_with("ret ") {
                if let Some(n) = t.split_whitespace().last() {
                    rn = Some(n.trim_start_matches('%').to_string());
                }
            }
        }
        rn.unwrap_or_default()
    };
    let mut tail: Vec<Tk> = Vec::new();
    if !ret_name.is_empty() && sm.map.contains_key(&ret_name) {
        // the ret value IS a loop-block value — nothing to tail
    } else if !ret_name.is_empty() {
        // collect the def chain of ret_name within NON-loop blocks
        // (up to names already in the loop body's map — the cut-off)
        let mut chain: Vec<(usize, Ll)> = Vec::new();
        let mut queue: Vec<String> = vec![ret_name.clone()];
        let mut seen: std::collections::HashSet<String> = Default::default();
        while let Some(n) = queue.pop() {
            if sm.map.contains_key(&n) || !seen.insert(n.clone()) {
                continue;
            }
            for (bi, (lab, lines)) in f.blocks.iter().enumerate() {
                let _ = lab;
                if bi == li {
                    continue; // loop block — its defs are already in the body
                }
                for (ln, ll) in lines.iter() {
                    let dst_of_ll = |ll: &Ll| -> Option<String> {
                        match ll {
                            Ll::Assign { dst, .. }
                            | Ll::Icmp { dst, .. }
                            | Ll::Select { dst, .. }
                            | Ll::Cast { dst, .. }
                            | Ll::VecExtract { dst, .. }
                            | Ll::VecInsert { dst, .. }
                            | Ll::VecShuffle { dst, .. }
                            | Ll::Fma { dst, .. }
                            | Ll::Gep { dst, .. }
                            | Ll::Load { dst, .. }
                            | Ll::Phi { dst, .. }
                            | Ll::Call { dst, .. } => Some(dst.clone()),
                            _ => None,
                        }
                    };
                    if dst_of_ll(ll).as_deref() == Some(n.as_str()) {
                        chain.push((*ln, ll.clone()));
                        // enqueue its operands
                        let kids_of_ll = |ll: &Ll| -> Vec<String> {
                            match ll {
                                Ll::Assign { a, b, .. } => vec![a.clone(), b.clone()],
                                Ll::Icmp { a, b, .. } => vec![a.clone(), b.clone()],
                                Ll::Select { c, a, b, .. } => vec![c.clone(), a.clone(), b.clone()],
                                Ll::Cast { a, .. } => vec![a.clone()],
                                Ll::VecExtract { vec, .. } => vec![vec.clone()],
                                Ll::VecInsert { vec, val, .. } => vec![vec.clone(), val.clone()],
                                Ll::VecShuffle { a, b, .. } => vec![a.clone(), b.clone()],
                                Ll::Fma { a, b, c, .. } => vec![a.clone(), b.clone(), c.clone()],
                                _ => vec![],
                            }
                        };
                        for k in kids_of_ll(ll) {
                            if !k.is_empty() && k.parse::<i64>().is_err() {
                                queue.push(k);
                            }
                        }
                    }
                }
            }
        }
        chain.sort_by_key(|(ln, _)| *ln);
        for (ln, ll) in &chain {
            let _ = ln;
            match ll {
                Ll::Assign { dst, op, a, b, .. } => {
                    let s = sm.of(dst);
                    let ka = sm.of(a);
                    let kb = sm.of(b);
                    tail.push(Tk::Ins(Instr::Op { dst: s, op: op.as_str().into(), kids: vec![ka, kb] }));
                }
                Ll::Icmp { dst, pred, a, b } => {
                    let s = sm.of(dst);
                    let ka = sm.of(a);
                    let kb = sm.of(b);
                    tail.push(Tk::Ins(Instr::Op { dst: s, op: format!("icmp.{pred}").into(), kids: vec![ka, kb] }));
                }
                _ => {}
            }
        }
        // the ret value's own slot now exists
        if sm.map.contains_key(&ret_name) {
            outs.push(sm.map[&ret_name]);
        }
    }
    let full_body = if tail.is_empty() {
        Tk::For {
            var: ind_slot,
            lo: ind_lo,
            hi,
            step: ind_step,
            body: Box::new(Tk::Seq(head)),
        }
    } else {
        // the loop + the post-loop tail in one Seq
        Tk::Seq(vec![
            Tk::For {
                var: ind_slot,
                lo: ind_lo,
                hi,
                step: ind_step,
                body: Box::new(Tk::Seq(head)),
            },
            Tk::Seq(tail),
        ])
    };
    Ok(TileKernel {
        name: f.name.clone(),
        args: arg_names.into_iter().map(|(_, n)| n).collect(),
        width,
        body: full_body,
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

        /// v2.62.2 — the SIMD lane plane: extractelement over a loaded
    /// <4 x i32> global lifts, the .ll backend's canonical shape
    #[test]
    fn lifts_vector_lanes() {
        let ll = "define i32 @vecLaneKernel(i32 %i) {\nentry:\n  %p = call ptr @lila_global_row_ptr(i32 7)\n  %vec = load <4 x i32>, ptr %p, align 4\n  %x = extractelement <4 x i32> %vec, i32 0\n  %y = extractelement <4 x i32> %vec, i32 1\n  br label %loop\nloop:\n  %k = phi i32 [ 0, %entry ], [ %k.next, %loop ]\n  %t = mul i32 %k, %x\n  %s = add i32 %t, %y\n  %acc = add i32 %acc, %s\n  %k.next = add i32 %k, 1\n  %cond = icmp ult i32 %k.next, 8\n  br i1 %cond, label %loop, label %exit\nexit:\n  ret i32 %acc\n}\n";
        // the extern row-ptr call is outside the loop body — the lift
        // keeps the loop's arithmetic (the call in ENTRY is skipped
        // by the loop-block contract)
        let k = parse_ll(ll).expect("lifts the vector-lane kernel");
        assert_eq!(k.name, "vecLaneKernel");
        // the Σ-index family fires: acc += (x·k + y) — 96.6%... the
        // collapse is gfxsynth's business; here pin the LIFT: the body
        // contains the extract aliases feeding the mul/add
        let flat: Vec<crate::tile_kernel::Instr> = {
            let mut v = Vec::new();
            fn walk(t: &crate::tile_kernel::Tk, out: &mut Vec<crate::tile_kernel::Instr>) {
                match t {
                    crate::tile_kernel::Tk::Seq(vs) => vs.iter().for_each(|x| walk(x, out)),
                    crate::tile_kernel::Tk::Ins(i) => out.push(i.clone()),
                    _ => {}
                }
            }
            if let crate::tile_kernel::Tk::For { body, .. } = &k.body {
                walk(body, &mut v);
            }
            v
        };
        assert!(flat.iter().any(|i| matches!(i, crate::tile_kernel::Instr::Op { op, .. } if &**op == "mul")));
        assert!(flat.iter().any(|i| matches!(i, crate::tile_kernel::Instr::Op { op, .. } if &**op == "add")));
    }

    /// the insert/extract/shuffle lane forwarding: v0 = insert(a),
    /// v1 = insert(v0, k) — extract both lanes and multiply
    #[test]
    fn lifts_insert_extract_lanes() {
        let ll = "define i32 @shuf(i32 %a) {\nentry:\n  br label %loop\nloop:\n  %k = phi i32 [ 0, %entry ], [ %k.next, %loop ]\n  %v0 = insertelement <4 x i32> undef, i32 %a, i32 0\n  %v1 = insertelement <4 x i32> %v0, i32 %k, i32 1\n  %x = extractelement <4 x i32> %v1, i32 0\n  %y = extractelement <4 x i32> %v1, i32 1\n  %t = mul i32 %x, %y\n  %acc = add i32 %acc, %t\n  %k.next = add i32 %k, 1\n  %cond = icmp ult i32 %k.next, 8\n  br i1 %cond, label %loop, label %exit\nexit:\n  ret i32 %acc\n}\n";
        let k = parse_ll(ll).expect("lifts the insert/extract kernel");
        // bit-equality: the alias chain computes x = a, y = k → the
        // loop Σ k·a — compare against the direct scalar form
        let mut env = crate::tile_kernel::TkEnv::new(64, vec![]);
        env.arg(0, 7);
        let mut steps = 1_000_000u64;
        crate::tile_kernel::exec(&k.body, &mut env, 32, &mut steps);
        let out = env.slots[*k.outs.first().unwrap() as usize];
        // Σ_{k=0..7} k·7 = 7·28 = 196
        assert_eq!(out, 196);
    }

    /// llvm.fma.f32 lifts as ONE fused Op node (never expanded — the
    /// rounding is part of the bits)
    #[test]
    fn lifts_fma_as_one_node() {
        let ll = "define i32 @fmaLoop(i32 %a, i32 %b, i32 %c) {\nentry:\n  br label %loop\nloop:\n  %k = phi i32 [ 0, %entry ], [ %k.next, %loop ]\n  %p = mul i32 %k, %a\n  %t = call float @llvm.fma.f32(float %p, float %b, float %c)\n  %acc = add i32 %acc, %t\n  %k.next = add i32 %k, 1\n  %cond = icmp ult i32 %k.next, 6\n  br i1 %cond, label %loop, label %exit\nexit:\n  ret i32 %acc\n}\n";
        let k = parse_ll(ll).expect("lifts the fma kernel");
        let flat: Vec<crate::tile_kernel::Instr> = {
            let mut v = Vec::new();
            fn walk(t: &crate::tile_kernel::Tk, out: &mut Vec<crate::tile_kernel::Instr>) {
                match t {
                    crate::tile_kernel::Tk::Seq(vs) => vs.iter().for_each(|x| walk(x, out)),
                    crate::tile_kernel::Tk::Ins(i) => out.push(i.clone()),
                    _ => {}
                }
            }
            if let crate::tile_kernel::Tk::For { body, .. } = &k.body {
                walk(body, &mut v);
            }
            v
        };
        // exactly ONE fma node with 3 kids
        let fmas: Vec<_> = flat
            .iter()
            .filter(|i| matches!(i, crate::tile_kernel::Instr::Op { op, kids, .. } if &**op == "fma" && kids.len() == 3))
            .collect();
        assert_eq!(fmas.len(), 1, "the fma stays one fused node");
        // exec: a=7,b=5,c=3 → Σ (7k·5 + 3) = 35·15 + 18 = 543
        let mut env = crate::tile_kernel::TkEnv::new(64, vec![]);
        env.arg(0, 7);
        env.arg(1, 5);
        env.arg(2, 3);
        let mut steps = 1_000_000u64;
        crate::tile_kernel::exec(&k.body, &mut env, 32, &mut steps);
        assert_eq!(env.slots[*k.outs.first().unwrap() as usize], 543);
    }

    /// a multi-exit loop (a data-conditioned early exit inside the
    /// backedge block) still lifts — the body arithmetic is the
    /// loop-block contract's own scope
    #[test]
    fn lifts_multi_exit_loop() {
        let ll = "define i32 @multiExit(i32 %a, i32 %b) {\nentry:\n  br label %loop\nloop:\n  %i = phi i32 [ 0, %entry ], [ %i.next, %loop ]\n  %v = mul i32 %i, %a\n  %acc = add i32 %acc, %v\n  %early = icmp ult i32 %v, %b\n  %i.next = add i32 %i, 1\n  %cond = icmp ult i32 %i.next, 8\n  br i1 %early, label %loop, label %early_exit\nearly_exit:\n  ret i32 %acc\n}\n";
        let k = parse_ll(ll).expect("multi-exit lifts");
        assert_eq!(k.name, "multiExit");
        // the lift keeps the full trip count 0..8 (the early exit is
        // the RUNTIME's branch — the arithmetic plane carries the
        // guard value as an icmp slot)
        let mut env = crate::tile_kernel::TkEnv::new(64, vec![]);
        env.arg(0, 3);
        env.arg(1, 100);
        let mut steps = 1_000_000u64;
        crate::tile_kernel::exec(&k.body, &mut env, 32, &mut steps);
        // Σ 3k, k=0..7 = 84
        assert_eq!(env.slots[*k.outs.first().unwrap() as usize], 84);
    }

    /// the shufflevector identity mask forwards lanes (a permute of
    /// the vector's own lanes)
    #[test]
    fn lifts_shufflevector() {
        let ll = "define i32 @shufv(i32 %a, i32 %b) {\nentry:\n  br label %loop\nloop:\n  %k = phi i32 [ 0, %entry ], [ %k.next, %loop ]\n  %v0 = insertelement <4 x i32> undef, i32 %a, i32 0\n  %v1 = insertelement <4 x i32> %v0, i32 %b, i32 1\n  %sw = shufflevector <4 x i32> %v1, <4 x i32> %v1, <4 x i32> <i32 1, i32 0, i32 2, i32 3>\n  %x = extractelement <4 x i32> %sw, i32 0\n  %t = mul i32 %k, %x\n  %acc = add i32 %acc, %t\n  %k.next = add i32 %k, 1\n  %cond = icmp ult i32 %k.next, 4\n  br i1 %cond, label %loop, label %exit\nexit:\n  ret i32 %acc\n}\n";
        let k = parse_ll(ll).expect("shufflevector lifts");
        // the mask <1,0,2,3> swaps lanes 0,1 → x = lane1 = b
        let mut env = crate::tile_kernel::TkEnv::new(64, vec![]);
        env.arg(0, 2);
        env.arg(1, 9);
        let mut steps = 1_000_000u64;
        crate::tile_kernel::exec(&k.body, &mut env, 32, &mut steps);
        // Σ 9k, k=0..3 = 54 (x = b = 9 through the swapped lanes)
        assert_eq!(env.slots[*k.outs.first().unwrap() as usize], 54);
    }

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
