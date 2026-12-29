//! Slice 15d: LSP server for the Lua/Lila front ends (`lilac lsp --stdio`).
//!
//! JSON-RPC 2.0 over stdin/stdout with `Content-Length` framing. Diagnostics
//! come from the real front ends: `front::lua::compile_lua` (lexer, parser,
//! inference, lowering and the LILA-SSA verifier) for `.lua`, and the LILA
//! lexer/parser for `.lila`. No second parser, no duplicated error strings.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::io::{Read, Write};

use crate::ast::{Expr, Program, Stmt, Ty};
use crate::forge::gltf::{parse_json, Json};
use crate::front;
use crate::front::lua_lex::{lex as lua_lex, LTok};
use crate::lexer::{Lexer, Tok};

/// 0-based LSP position range.
#[derive(Clone, Copy, Debug)]
struct Range {
    sl: u32,
    sc: u32,
    el: u32,
    ec: u32,
}

#[derive(Clone, Debug)]
struct Symbol {
    name: String,
    kind: u32,
    range: Range,
    sel: Range,
    children: Vec<Symbol>,
}

#[derive(Clone, Debug)]
struct Diagnostic {
    code: Option<String>,
    range: Range,
    message: String,
}

// ---------------------------------------------------------------------------
// JSON encoding helpers
// ---------------------------------------------------------------------------

fn json_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0c}' => out.push_str("\\f"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn json_id(id: Option<&Json>) -> String {
    match id {
        None | Some(Json::Null) => "null".to_string(),
        Some(Json::Bool(b)) => b.to_string(),
        Some(Json::Num(n)) => {
            if n.fract() == 0.0 && *n >= i64::MIN as f64 && *n <= i64::MAX as f64 {
                format!("{}", *n as i64)
            } else {
                format!("{}", n)
            }
        }
        Some(Json::Str(s)) => json_str(s),
        Some(other) => json_to_string(other),
    }
}

fn json_to_string(v: &Json) -> String {
    match v {
        Json::Null => "null".to_string(),
        Json::Bool(b) => b.to_string(),
        Json::Num(n) => {
            if n.fract() == 0.0 && *n >= i64::MIN as f64 && *n <= i64::MAX as f64 {
                format!("{}", *n as i64)
            } else {
                format!("{}", n)
            }
        }
        Json::Str(s) => json_str(s),
        Json::Arr(a) => {
            let items: Vec<String> = a.iter().map(json_to_string).collect();
            format!("[{}]", items.join(","))
        }
        Json::Obj(pairs) => {
            let items: Vec<String> = pairs
                .iter()
                .map(|(k, v)| format!("{}:{}", json_str(k), json_to_string(v)))
                .collect();
            format!("{{{}}}", items.join(","))
        }
    }
}

fn range_json(r: &Range) -> String {
    format!(
        "{{\"start\":{{\"line\":{},\"character\":{}}},\"end\":{{\"line\":{},\"character\":{}}}}}",
        r.sl, r.sc, r.el, r.ec
    )
}

fn symbol_json(s: &Symbol) -> String {
    let mut out = format!(
        "{{\"name\":{},\"kind\":{},\"range\":{},\"selectionRange\":{}",
        json_str(&s.name),
        s.kind,
        range_json(&s.range),
        range_json(&s.sel)
    );
    if !s.children.is_empty() {
        let kids: Vec<String> = s.children.iter().map(symbol_json).collect();
        out.push_str(&format!(",\"children\":[{}]", kids.join(",")));
    }
    out.push('}');
    out
}

fn diagnostic_json(d: &Diagnostic) -> String {
    let code = match &d.code {
        Some(c) => format!(",\"code\":{}", json_str(c)),
        None => String::new(),
    };
    format!(
        "{{\"range\":{},\"severity\":1,\"source\":\"lila\"{},\"message\":{}}}",
        range_json(&d.range),
        code,
        json_str(&d.message)
    )
}

// ---------------------------------------------------------------------------
// Framing + transport
// ---------------------------------------------------------------------------

enum Frame {
    Eof,
    Bad(String),
    Body(Vec<u8>),
}

fn read_frame<R: Read>(r: &mut R) -> Frame {
    let mut hdr: Vec<u8> = Vec::new();
    let mut b = [0u8; 1];
    loop {
        match r.read(&mut b) {
            Ok(0) => {
                return if hdr.is_empty() {
                    Frame::Eof
                } else {
                    Frame::Bad("truncated header".to_string())
                };
            }
            Ok(_) => hdr.push(b[0]),
            Err(_) => return Frame::Eof,
        }
        if hdr.len() >= 4 && &hdr[hdr.len() - 4..] == b"\r\n\r\n" {
            break;
        }
        if hdr.len() > 65536 {
            return Frame::Bad("header too large".to_string());
        }
    }
    let hs = String::from_utf8_lossy(&hdr[..hdr.len() - 4]).into_owned();
    let mut len: Option<u64> = None;
    let mut malformed = false;
    for line in hs.split("\r\n") {
        if line.is_empty() {
            continue;
        }
        match line.find(':') {
            Some(colon) => {
                let name = line[..colon].trim();
                let val = line[colon + 1..].trim();
                if name.eq_ignore_ascii_case("Content-Length") {
                    match val.parse::<u64>() {
                        Ok(n) if n <= 64 * 1024 * 1024 => {
                            if len.is_some() {
                                malformed = true;
                            } else {
                                len = Some(n);
                            }
                        }
                        _ => malformed = true,
                    }
                }
            }
            None => malformed = true,
        }
    }
    let Some(n) = len else {
        return Frame::Bad("missing or invalid Content-Length".to_string());
    };
    let mut body = vec![0u8; n as usize];
    if r.read_exact(&mut body).is_err() {
        return Frame::Bad("truncated body".to_string());
    }
    if malformed {
        return Frame::Bad("malformed header".to_string());
    }
    Frame::Body(body)
}

fn send_message<W: Write>(out: &mut W, body: &str) {
    let bytes = body.as_bytes();
    let _ = write!(out, "Content-Length: {}\r\n\r\n", bytes.len());
    let _ = out.write_all(bytes);
    let _ = out.flush();
}

fn send_result<W: Write>(out: &mut W, id: Option<&Json>, result: &str) {
    let Some(id) = id else { return };
    let body = format!(
        "{{\"jsonrpc\":\"2.0\",\"id\":{},\"result\":{}}}",
        json_id(Some(id)),
        result
    );
    send_message(out, &body);
}

fn send_error<W: Write>(out: &mut W, id: Option<&Json>, code: i64, message: &str) {
    let body = format!(
        "{{\"jsonrpc\":\"2.0\",\"id\":{},\"error\":{{\"code\":{},\"message\":{}}}}}",
        json_id(id),
        code,
        json_str(message)
    );
    send_message(out, &body);
}

fn send_diagnostics<W: Write>(out: &mut W, uri: &str, diags: &[Diagnostic]) {
    let items: Vec<String> = diags.iter().map(diagnostic_json).collect();
    let body = format!(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":{},\"diagnostics\":[{}]}}}}",
        json_str(uri),
        items.join(",")
    );
    send_message(out, &body);
}

// ---------------------------------------------------------------------------
// Diagnostics from the real front ends
// ---------------------------------------------------------------------------

fn extract_code(msg: &str) -> Option<String> {
    let bytes = msg.as_bytes();
    let mut i = 0;
    while i + 2 < bytes.len() {
        if bytes[i] == b'E' && bytes[i + 1] == b'_' {
            let start = i;
            let mut j = i + 2;
            while j < bytes.len()
                && (bytes[j].is_ascii_uppercase()
                    || bytes[j].is_ascii_digit()
                    || bytes[j] == b'_')
            {
                j += 1;
            }
            let code = &msg[start..j];
            if code.len() > 2 {
                return Some(code.to_string());
            }
        }
        i += 1;
    }
    None
}

fn parse_u32_at(bytes: &[u8], mut i: usize) -> Option<(u32, usize)> {
    let start = i;
    let mut n: u64 = 0;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        n = n.saturating_mul(10).saturating_add((bytes[i] - b'0') as u64);
        i += 1;
    }
    if i == start || n > u32::MAX as u64 {
        None
    } else {
        Some((n as u32, i))
    }
}

/// Parse `line L:C` (LILA lexer/parser messages).
fn parse_line_col(msg: &str) -> Option<(u32, u32)> {
    let bytes = msg.as_bytes();
    let mut from = 0usize;
    while let Some(rel) = msg[from..].find("line ") {
        let mut i = from + rel + 5;
        if let Some((l, j)) = parse_u32_at(bytes, i) {
            i = j;
            if i < bytes.len() && bytes[i] == b':' {
                if let Some((c, _)) = parse_u32_at(bytes, i + 1) {
                    return Some((l, c));
                }
            }
        }
        from += rel + 5;
    }
    None
}

/// Parse `E_LUA_<CODE>:L:C:` (Lua `lerr` messages).
fn parse_lua_line_col(msg: &str) -> Option<(u32, u32)> {
    let bytes = msg.as_bytes();
    let start = msg.find("E_LUA_")?;
    let mut i = start + 6;
    while i < bytes.len()
        && (bytes[i].is_ascii_uppercase() || bytes[i].is_ascii_digit() || bytes[i] == b'_')
    {
        i += 1;
    }
    if i >= bytes.len() || bytes[i] != b':' {
        return None;
    }
    let (l, j) = parse_u32_at(bytes, i + 1)?;
    if j >= bytes.len() || bytes[j] != b':' {
        return None;
    }
    let (c, _) = parse_u32_at(bytes, j + 1)?;
    Some((l, c))
}

fn diag_at(code: Option<String>, line1: u32, col1: u32, message: String) -> Diagnostic {
    let sl = line1.saturating_sub(1);
    let sc = col1.saturating_sub(1);
    let el = sl;
    let ec = sc.saturating_add(1);
    Diagnostic {
        code,
        range: Range { sl, sc, el, ec },
        message,
    }
}

fn lua_diagnostics(text: &str) -> Vec<Diagnostic> {
    match front::lua::compile_lua(text) {
        Ok(_) => Vec::new(),
        Err(e) => {
            let code = extract_code(&e);
            let (l, c) = parse_lua_line_col(&e).unwrap_or((1, 1));
            let message = match &code {
                Some(cd) if e.contains(cd) => e.clone(),
                Some(cd) => format!("{}: {}", cd, e),
                None => e.clone(),
            };
            vec![diag_at(code, l, c, message)]
        }
    }
}

fn lila_diagnostics(text: &str) -> Vec<Diagnostic> {
    match Lexer::new(text).tokenize() {
        Err(e) => {
            let code = Some("E_LILA_LEX".to_string());
            let (l, c) = parse_line_col(&e).unwrap_or((1, 1));
            let message = format!("E_LILA_LEX: {}", e);
            vec![diag_at(code, l, c, message)]
        }
        Ok((toks, atoms)) => {
            let mut p = crate::parser::Parser::new(toks, atoms);
            let res = p.parse_program();
            let mut errs = p.errors.clone();
            if let Err(e) = res {
                if !errs.contains(&e) {
                    errs.push(e);
                }
            }
            errs.into_iter()
                .map(|e| {
                    let code = Some("E_LILA_PARSE".to_string());
                    let (l, c) = parse_line_col(&e).unwrap_or((1, 1));
                    let message = format!("E_LILA_PARSE: {}", e);
                    diag_at(code, l, c, message)
                })
                .collect()
        }
    }
}

fn extension_of(uri: &str) -> Option<&'static str> {
    let path = uri.split('?').next().unwrap_or(uri);
    if path.ends_with(".lua") {
        Some("lua")
    } else if path.ends_with(".lila") {
        Some("lila")
    } else {
        None
    }
}

fn diagnostics_for(uri: &str, text: &str) -> Vec<Diagnostic> {
    match extension_of(uri) {
        Some("lua") => lua_diagnostics(text),
        Some("lila") => lila_diagnostics(text),
        _ => Vec::new(),
    }
}

// ---------------------------------------------------------------------------
// Symbols + definitions (reuse the real lexers/parsers for names)
// ---------------------------------------------------------------------------

fn line_end_char(text: &str, line0: u32) -> u32 {
    let line = text.split('\n').nth(line0 as usize).unwrap_or("");
    let line = line.strip_suffix('\r').unwrap_or(line);
    line.chars().count() as u32
}

fn tok_len(s: &str) -> u32 {
    s.chars().count() as u32
}

struct BlockFrame {
    await_do: bool,
}

fn lua_block_end(tokens: &[front::lua_lex::Token], start_idx: usize) -> Option<(u32, u32)> {
    let mut stack: Vec<BlockFrame> = Vec::new();
    stack.push(BlockFrame { await_do: false });
    for t in tokens.iter().skip(start_idx + 1) {
        match &t.tok {
            LTok::Kw("function") => stack.push(BlockFrame { await_do: false }),
            LTok::Kw("if") => stack.push(BlockFrame { await_do: false }),
            LTok::Kw("while") | LTok::Kw("for") => stack.push(BlockFrame { await_do: true }),
            LTok::Kw("do") => {
                if let Some(top) = stack.last_mut() {
                    if top.await_do {
                        top.await_do = false;
                    } else {
                        stack.push(BlockFrame { await_do: false });
                    }
                }
            }
            LTok::Kw("repeat") => stack.push(BlockFrame { await_do: false }),
            LTok::Kw("until") => {
                stack.pop();
                if stack.is_empty() {
                    return Some((t.line - 1, t.col - 1 + 5));
                }
            }
            LTok::Kw("end") => {
                stack.pop();
                if stack.is_empty() {
                    return Some((t.line - 1, t.col - 1 + 3));
                }
            }
            _ => {}
        }
    }
    None
}

#[derive(Clone)]
enum LuaHint {
    Binding(String),
    Target {
        name: String,
        start_idx: usize,
        name_idx: usize,
        sel_len: u32,
    },
}

struct LuaFuncMeta {
    id: usize,
    fidx: usize,
    end: (u32, u32),
    name: Option<String>,
    start_idx: usize,
    name_idx: usize,
    sel_len: u32,
    parent: Option<usize>,
    visited: bool,
}

fn lua_tok_at(tokens: &[front::lua_lex::Token], pos: front::lua::Pos) -> Option<usize> {
    tokens.iter().position(|t| t.line == pos.line && t.col == pos.col)
}

fn lua_find_ident_after(tokens: &[front::lua_lex::Token], from: usize, name: &str) -> Option<usize> {
    tokens
        .iter()
        .enumerate()
        .skip(from + 1)
        .find(|(_, t)| matches!(&t.tok, LTok::Ident(s) if s == name))
        .map(|(i, _)| i)
}

fn lua_find_ident_before(tokens: &[front::lua_lex::Token], before: usize, name: &str) -> Option<usize> {
    (0..before.min(tokens.len()))
        .rev()
        .find(|&i| matches!(&tokens[i].tok, LTok::Ident(s) if s == name))
}

fn lua_find_key_before(tokens: &[front::lua_lex::Token], before: usize, name: &str) -> Option<usize> {
    (0..before.min(tokens.len())).rev().find(|&i| match &tokens[i].tok {
        LTok::Ident(s) | LTok::Str(s) => s == name,
        _ => false,
    })
}

fn lua_expr_start_pos(e: &front::lua::Expr) -> front::lua::Pos {
    match &e.k {
        front::lua::LExpr::Field(inner, _)
        | front::lua::LExpr::Index(inner, _)
        | front::lua::LExpr::Call(inner, _) => lua_expr_start_pos(inner),
        _ => e.pos,
    }
}

fn lua_set_func(
    metas: &mut HashMap<usize, LuaFuncMeta>,
    id: usize,
    name: String,
    start_idx: usize,
    name_idx: usize,
    sel_len: u32,
    parent: Option<usize>,
) {
    if let Some(m) = metas.get_mut(&id) {
        if m.name.is_none() {
            m.name = Some(name);
            m.start_idx = start_idx;
            m.name_idx = name_idx;
            m.sel_len = sel_len;
        }
        if m.parent.is_none() && parent.is_some() {
            m.parent = parent;
        }
    }
}

fn lua_visit_func(
    id: usize,
    parent: Option<usize>,
    prog: &front::lua::LuaProgram,
    tokens: &[front::lua_lex::Token],
    metas: &mut HashMap<usize, LuaFuncMeta>,
) {
    if metas.get(&id).map(|m| m.visited).unwrap_or(true) {
        return;
    }
    if let Some(m) = metas.get_mut(&id) {
        m.visited = true;
        if m.parent.is_none() && parent.is_some() {
            m.parent = parent;
        }
    }
    if let Some(f) = prog.funcs.iter().find(|f| f.id == id) {
        lua_visit_stmts(&f.body, Some(id), prog, tokens, metas);
    }
}

fn lua_assign_hint(
    t: &front::lua::Expr,
    tokens: &[front::lua_lex::Token],
    val: &front::lua::Expr,
    metas: &HashMap<usize, LuaFuncMeta>,
) -> Option<LuaHint> {
    let val_fidx = match &val.k {
        front::lua::LExpr::Func(id) => metas.get(id).map(|m| m.fidx),
        _ => None,
    };
    match &t.k {
        front::lua::LExpr::Ident(name) => {
            let ti = lua_tok_at(tokens, t.pos)?;
            Some(LuaHint::Target {
                name: name.clone(),
                start_idx: ti,
                name_idx: ti,
                sel_len: tok_len(name),
            })
        }
        front::lua::LExpr::Field(_, name) => {
            let fidx = val_fidx?;
            let ni = lua_find_ident_before(tokens, fidx, name)?;
            let si = lua_tok_at(tokens, lua_expr_start_pos(t)).unwrap_or(ni);
            Some(LuaHint::Target {
                name: name.clone(),
                start_idx: si,
                name_idx: ni,
                sel_len: tok_len(name),
            })
        }
        front::lua::LExpr::Index(_, key) => {
            let front::lua::LExpr::Str(name) = &key.k else {
                return None;
            };
            let fidx = val_fidx?;
            let ki = lua_find_key_before(tokens, fidx, name)?;
            let si = lua_tok_at(tokens, lua_expr_start_pos(t)).unwrap_or(ki);
            let sl = if matches!(tokens.get(ki).map(|t| &t.tok), Some(LTok::Str(_))) {
                tok_len(name) + 2
            } else {
                tok_len(name)
            };
            Some(LuaHint::Target {
                name: name.clone(),
                start_idx: si,
                name_idx: ki,
                sel_len: sl,
            })
        }
        _ => None,
    }
}

fn lua_visit_expr(
    e: &front::lua::Expr,
    parent: Option<usize>,
    hint: Option<LuaHint>,
    prog: &front::lua::LuaProgram,
    tokens: &[front::lua_lex::Token],
    metas: &mut HashMap<usize, LuaFuncMeta>,
) {
    match &e.k {
        front::lua::LExpr::Func(id) => {
            let fidx = metas.get(id).map(|m| m.fidx).unwrap_or(0);
            let (name, start_idx, name_idx, sel_len) = match hint {
                Some(LuaHint::Binding(n)) => {
                    let ni = lua_find_ident_before(tokens, fidx, &n).unwrap_or(fidx);
                    (n.clone(), ni, ni, tok_len(&n))
                }
                Some(LuaHint::Target { name, start_idx, name_idx, sel_len }) => {
                    (name, start_idx, name_idx, sel_len)
                }
                None => {
                    let t = &tokens[fidx];
                    let ni = format!("<anonymous>@{}:{}", t.line, t.col);
                    (ni, fidx, fidx, tok_len("function"))
                }
            };
            lua_set_func(metas, *id, name, start_idx, name_idx, sel_len, parent);
            lua_visit_func(*id, parent, prog, tokens, metas);
        }
        front::lua::LExpr::Bin(_, a, b) => {
            lua_visit_expr(a, parent, None, prog, tokens, metas);
            lua_visit_expr(b, parent, None, prog, tokens, metas);
        }
        front::lua::LExpr::Un(_, a) => {
            lua_visit_expr(a, parent, None, prog, tokens, metas);
        }
        front::lua::LExpr::Call(callee, args) => {
            lua_visit_expr(callee, parent, None, prog, tokens, metas);
            for a in args {
                lua_visit_expr(a, parent, None, prog, tokens, metas);
            }
        }
        front::lua::LExpr::Index(base, idx) => {
            lua_visit_expr(base, parent, None, prog, tokens, metas);
            lua_visit_expr(idx, parent, None, prog, tokens, metas);
        }
        front::lua::LExpr::Field(base, _) => {
            lua_visit_expr(base, parent, None, prog, tokens, metas);
        }
        front::lua::LExpr::Table(fields) => {
            for (kopt, val) in fields {
                let mut vhint = None;
                if let Some(k) = kopt {
                    if let front::lua::LExpr::Str(n) = &k.k {
                        if let front::lua::LExpr::Func(id) = &val.k {
                            let fidx = metas.get(id).map(|m| m.fidx).unwrap_or(0);
                            if let Some(ki) = lua_find_key_before(tokens, fidx, n) {
                                let sl = if matches!(tokens.get(ki).map(|t| &t.tok), Some(LTok::Str(_))) {
                                    tok_len(n) + 2
                                } else {
                                    tok_len(n)
                                };
                                vhint = Some(LuaHint::Target {
                                    name: n.clone(),
                                    start_idx: ki,
                                    name_idx: ki,
                                    sel_len: sl,
                                });
                            } else {
                                vhint = Some(LuaHint::Binding(n.clone()));
                            }
                        }
                    } else {
                        lua_visit_expr(k, parent, None, prog, tokens, metas);
                    }
                }
                lua_visit_expr(val, parent, vhint, prog, tokens, metas);
            }
        }
        _ => {}
    }
}

fn lua_visit_stmts(
    stmts: &[front::lua::LStmt],
    parent: Option<usize>,
    prog: &front::lua::LuaProgram,
    tokens: &[front::lua_lex::Token],
    metas: &mut HashMap<usize, LuaFuncMeta>,
) {
    for st in stmts {
        match st {
            front::lua::LStmt::Local(names, vals) => {
                for (i, v) in vals.iter().enumerate() {
                    let hint = names.get(i).map(|n| LuaHint::Binding(n.clone()));
                    lua_visit_expr(v, parent, hint, prog, tokens, metas);
                }
            }
            front::lua::LStmt::LocalFunc(name, id) => {
                if let Some(m) = metas.get(id) {
                    let fidx = m.fidx;
                    let start_idx = if fidx > 0 && matches!(tokens.get(fidx - 1).map(|t| &t.tok), Some(LTok::Kw("local"))) {
                        fidx - 1
                    } else {
                        fidx
                    };
                    let ni = lua_find_ident_after(tokens, fidx, name).unwrap_or(fidx);
                    lua_set_func(metas, *id, name.clone(), start_idx, ni, tok_len(name), parent);
                }
                lua_visit_func(*id, parent, prog, tokens, metas);
            }
            front::lua::LStmt::Assign(targets, vals) => {
                for (i, v) in vals.iter().enumerate() {
                    let hint = targets.get(i).and_then(|t| lua_assign_hint(t, tokens, v, metas));
                    lua_visit_expr(v, parent, hint, prog, tokens, metas);
                }
                for t in targets {
                    lua_visit_expr(t, parent, None, prog, tokens, metas);
                }
            }
            front::lua::LStmt::Call(e) => {
                lua_visit_expr(e, parent, None, prog, tokens, metas);
            }
            front::lua::LStmt::If(arms, else_b) => {
                for (cond, body) in arms {
                    lua_visit_expr(cond, parent, None, prog, tokens, metas);
                    lua_visit_stmts(body, parent, prog, tokens, metas);
                }
                lua_visit_stmts(else_b, parent, prog, tokens, metas);
            }
            front::lua::LStmt::While(cond, body) => {
                lua_visit_expr(cond, parent, None, prog, tokens, metas);
                lua_visit_stmts(body, parent, prog, tokens, metas);
            }
            front::lua::LStmt::Repeat(body, cond) => {
                lua_visit_stmts(body, parent, prog, tokens, metas);
                lua_visit_expr(cond, parent, None, prog, tokens, metas);
            }
            front::lua::LStmt::ForNum(_, a, b, c, body) => {
                lua_visit_expr(a, parent, None, prog, tokens, metas);
                lua_visit_expr(b, parent, None, prog, tokens, metas);
                if let Some(c) = c {
                    lua_visit_expr(c, parent, None, prog, tokens, metas);
                }
                lua_visit_stmts(body, parent, prog, tokens, metas);
            }
            front::lua::LStmt::ForGen(_, e, body) => {
                lua_visit_expr(e, parent, None, prog, tokens, metas);
                lua_visit_stmts(body, parent, prog, tokens, metas);
            }
            front::lua::LStmt::Return(exprs) => {
                for e in exprs {
                    lua_visit_expr(e, parent, None, prog, tokens, metas);
                }
            }
            front::lua::LStmt::Do(body) => {
                lua_visit_stmts(body, parent, prog, tokens, metas);
            }
            front::lua::LStmt::Break => {}
        }
    }
}

/// Collect one metadata entry per `FuncDef`: its declaration name, binding
/// token, range end and lexical parent function id. Traversal is AST-driven so
/// aliases such as `local f = function ... end; t.f = f` never name the same
/// function twice.
fn lua_collect_metas(
    text: &str,
    prog: &front::lua::LuaProgram,
    tokens: &[front::lua_lex::Token],
) -> HashMap<usize, LuaFuncMeta> {
    let mut metas: HashMap<usize, LuaFuncMeta> = HashMap::new();
    for f in &prog.funcs {
        let Some(pos_idx) = lua_tok_at(tokens, f.pos) else {
            continue;
        };
        let fidx = if matches!(tokens[pos_idx].tok, LTok::Kw("function")) {
            pos_idx
        } else if pos_idx > 0 && matches!(tokens[pos_idx - 1].tok, LTok::Kw("function")) {
            pos_idx - 1
        } else {
            pos_idx
        };
        let end = lua_block_end(tokens, fidx).unwrap_or_else(|| {
            let line = lua_lex_end_line(text, tokens[fidx].line.saturating_sub(1));
            (line, line_end_char(text, line))
        });
        metas.insert(
            f.id,
            LuaFuncMeta {
                id: f.id,
                fidx,
                end,
                name: None,
                start_idx: fidx,
                name_idx: fidx,
                sel_len: tok_len("function"),
                parent: None,
                visited: false,
            },
        );
    }
    for f in &prog.funcs {
        if let Some(name) = &f.name {
            if let Some(m) = metas.get(&f.id) {
                let fidx = m.fidx;
                let ni = lua_find_ident_after(tokens, fidx, name).unwrap_or(fidx);
                lua_set_func(&mut metas, f.id, name.clone(), fidx, ni, tok_len(name), None);
            }
        }
    }
    for f in &prog.funcs {
        if f.name.is_some() {
            lua_visit_func(f.id, None, prog, tokens, &mut metas);
        }
    }
    lua_visit_stmts(&prog.main, None, prog, tokens, &mut metas);
    let mut rest: Vec<usize> = metas.values().filter(|m| !m.visited).map(|m| m.id).collect();
    rest.sort_by_key(|id| {
        let m = &metas[id];
        let t = &tokens[m.fidx];
        (t.line, t.col, *id)
    });
    for id in rest {
        if let Some(m) = metas.get(&id) {
            let fidx = m.fidx;
            let t = &tokens[fidx];
            let fallback = format!("<anonymous>@{}:{}", t.line, t.col);
            lua_set_func(&mut metas, id, fallback, fidx, fidx, tok_len("function"), None);
        }
        lua_visit_func(id, None, prog, tokens, &mut metas);
    }
    metas
}

fn lua_build_symbol(
    id: usize,
    metas: &HashMap<usize, LuaFuncMeta>,
    tokens: &[front::lua_lex::Token],
    kids: &HashMap<usize, Vec<usize>>,
) -> Symbol {
    let m = &metas[&id];
    let st = &tokens[m.start_idx];
    let nt = &tokens[m.name_idx];
    let sl = st.line.saturating_sub(1);
    let sc = st.col.saturating_sub(1);
    let (el, ec) = m.end;
    let nsl = nt.line.saturating_sub(1);
    let nsc = nt.col.saturating_sub(1);
    let mut children = Vec::new();
    if let Some(ids) = kids.get(&id) {
        for k in ids {
            children.push(lua_build_symbol(*k, metas, tokens, kids));
        }
    }
    Symbol {
        name: m.name.clone().unwrap_or_default(),
        kind: 12,
        range: Range { sl, sc, el, ec },
        sel: Range { sl: nsl, sc: nsc, el: nsl, ec: nsc + m.sel_len },
        children,
    }
}

fn lua_symbols(text: &str) -> Vec<Symbol> {
    let Ok(tokens) = lua_lex(text) else {
        return Vec::new();
    };
    let Ok(prog) = front::lua::parse(text) else {
        return Vec::new();
    };
    let metas = lua_collect_metas(text, &prog, &tokens);
    let mut kids: HashMap<usize, Vec<usize>> = HashMap::new();
    let mut roots: Vec<usize> = Vec::new();
    for m in metas.values() {
        match m.parent {
            Some(pid) if metas.contains_key(&pid) => {
                kids.entry(pid).or_default().push(m.id);
            }
            _ => roots.push(m.id),
        }
    }
    roots.sort_by_key(|id| {
        let m = &metas[id];
        let t = &tokens[m.start_idx];
        (t.line, t.col, m.name.clone())
    });
    let mut out: Vec<Symbol> = roots
        .iter()
        .map(|id| lua_build_symbol(*id, &metas, &tokens, &kids))
        .collect();
    // Top-level global assignments in main (`x = ...`, `x, y = ...`). A
    // function expression assignment is already covered by its function symbol.
    for st in &prog.main {
        let front::lua::LStmt::Assign(targets, vals) = st else {
            continue;
        };
        for (i, t) in targets.iter().enumerate() {
            let front::lua::LExpr::Ident(name) = &t.k else {
                continue;
            };
            if vals
                .get(i)
                .map(|v| matches!(v.k, front::lua::LExpr::Func(_)))
                .unwrap_or(false)
            {
                continue;
            }
            let sl = t.pos.line.saturating_sub(1);
            let sc = t.pos.col.saturating_sub(1);
            let ec = line_end_char(text, sl).max(sc + tok_len(name));
            out.push(Symbol {
                name: name.clone(),
                kind: 13,
                range: Range { sl, sc, el: sl, ec },
                sel: Range { sl, sc, el: sl, ec: sc + tok_len(name) },
                children: Vec::new(),
            });
        }
    }
    sort_symbols(&mut out);
    out
}

fn lua_lex_end_line(text: &str, sl: u32) -> u32 {
    let total = text.split('\n').count() as u32;
    if total == 0 {
        0
    } else {
        sl.min(total.saturating_sub(1))
    }
}

fn lila_tokens(text: &str) -> Option<Vec<(Tok, u32, u32)>> {
    Lexer::new(text).tokenize().ok().map(|(t, _)| t)
}

fn tok_is_kw(tok: &Tok, kw: &str) -> bool {
    matches!(tok, Tok::Ident(s) if s == kw)
}

fn lila_tok_end_char(tok: &Tok, line: u32, col: u32) -> u32 {
    let _ = line;
    let len = match tok {
        Tok::Ident(s) => tok_len(s),
        Tok::Int(v) => v.to_string().chars().count() as u32,
        Tok::Fix(_) | Tok::F32(_) | Tok::F64(_) | Tok::I64(_) | Tok::U64(_) | Tok::DD(_, _) => 1,
        Tok::Str(s) => tok_len(s) + 2,
        _ => 1,
    };
    col.saturating_sub(1) + len
}

fn lila_match_brace(tokens: &[(Tok, u32, u32)], open: usize) -> Option<usize> {
    let mut depth: i32 = 0;
    for (j, (tok, _, _)) in tokens.iter().enumerate().skip(open) {
        match tok {
            Tok::LBrace => depth += 1,
            Tok::RBrace => {
                depth -= 1;
                if depth == 0 {
                    return Some(j);
                }
            }
            _ => {}
        }
    }
    None
}

fn lila_field_children(tokens: &[(Tok, u32, u32)], open: usize, close: usize) -> Vec<Symbol> {
    let mut starts: Vec<usize> = Vec::new();
    let mut depth: i32 = 0;
    for j in open + 1..close {
        match tokens[j].0 {
            Tok::LBrace => depth += 1,
            Tok::RBrace => depth -= 1,
            _ => {}
        }
        if depth == 0 {
            if matches!(tokens[j].0, Tok::Ident(_))
                && matches!(tokens.get(j + 1).map(|t| &t.0), Some(Tok::Colon))
            {
                starts.push(j);
            }
        }
    }
    let mut out = Vec::new();
    for k in 0..starts.len() {
        let s = starts[k];
        let next = if k + 1 < starts.len() { starts[k + 1] } else { close };
        let Tok::Ident(name) = &tokens[s].0 else { continue };
        let (sl1, sc1) = (tokens[s].1, tokens[s].2);
        let sl = sl1.saturating_sub(1);
        let sc = sc1.saturating_sub(1);
        let sel = Range { sl, sc, el: sl, ec: sc + tok_len(name) };
        let end_idx = if next > s + 1 { next - 1 } else { s };
        let (el1, ec1) = (tokens[end_idx].1, tokens[end_idx].2);
        let range = Range {
            sl,
            sc,
            el: el1.saturating_sub(1),
            ec: lila_tok_end_char(&tokens[end_idx].0, el1, ec1),
        };
        out.push(Symbol {
            name: name.clone(),
            kind: 8,
            range,
            sel,
            children: Vec::new(),
        });
    }
    out
}

fn lila_global_decls(text: &str, tokens: &[(Tok, u32, u32)], open: usize, close: usize) -> Vec<Symbol> {
    let mut out = Vec::new();
    let mut depth: i32 = 0;
    let mut j = open + 1;
    while j < close {
        match tokens[j].0 {
            Tok::LBrace => depth += 1,
            Tok::RBrace => depth -= 1,
            _ => {}
        }
        if depth == 0 && tok_is_kw(&tokens[j].0, "arr") {
            let mut s = j + 1;
            let mut d: i32 = 0;
            while s < close {
                match tokens[s].0 {
                    Tok::LBrace => d += 1,
                    Tok::RBrace => d -= 1,
                    Tok::Semi if d == 0 => break,
                    _ => {}
                }
                s += 1;
            }
            let mut last: Option<usize> = None;
            for k in j + 1..s.min(close) {
                if matches!(tokens[k].0, Tok::Ident(_)) {
                    last = Some(k);
                }
            }
            if let Some(k) = last {
                if let Tok::Ident(name) = &tokens[k].0 {
                    let (l, c) = (tokens[k].1, tokens[k].2);
                    let sl = l.saturating_sub(1);
                    let sc = c.saturating_sub(1);
                    let ec = line_end_char(text, sl).max(sc + tok_len(name));
                    out.push(Symbol {
                        name: name.clone(),
                        kind: 13,
                        range: Range { sl, sc, el: sl, ec },
                        sel: Range { sl, sc, el: sl, ec: sc + tok_len(name) },
                        children: Vec::new(),
                    });
                }
            }
            j = if s < close { s + 1 } else { close };
            continue;
        }
        if depth == 0 {
            if let Tok::Ident(name) = &tokens[j].0 {
                if matches!(tokens.get(j + 1).map(|t| &t.0), Some(Tok::Colon)) {
                    let (l, c) = (tokens[j].1, tokens[j].2);
                    let sl = l.saturating_sub(1);
                    let sc = c.saturating_sub(1);
                    let ec = line_end_char(text, sl).max(sc + tok_len(name));
                    out.push(Symbol {
                        name: name.clone(),
                        kind: 13,
                        range: Range { sl, sc, el: sl, ec },
                        sel: Range { sl, sc, el: sl, ec: sc + tok_len(name) },
                        children: Vec::new(),
                    });
                    j += 1;
                    continue;
                }
            }
        }
        j += 1;
    }
    out
}

fn lila_enum_children(tokens: &[(Tok, u32, u32)], open: usize, close: usize) -> Vec<Symbol> {
    let mut out = Vec::new();
    let mut j = open + 1;
    while j < close {
        if let Tok::Ident(name) = &tokens[j].0 {
            let (l, c) = (tokens[j].1, tokens[j].2);
            let sl = l.saturating_sub(1);
            let sc = c.saturating_sub(1);
            let sel = Range { sl, sc, el: sl, ec: sc + tok_len(name) };
            out.push(Symbol {
                name: name.clone(),
                kind: 22,
                range: sel,
                sel,
                children: Vec::new(),
            });
            j += 1;
            if matches!(tokens.get(j).map(|t| &t.0), Some(Tok::Eq)) {
                let mut d: i32 = 0;
                while j < close {
                    match tokens[j].0 {
                        Tok::LBrace => d += 1,
                        Tok::RBrace => d -= 1,
                        Tok::Comma if d == 0 => break,
                        _ => {}
                    }
                    j += 1;
                }
            }
        } else {
            j += 1;
        }
        if matches!(tokens.get(j).map(|t| &t.0), Some(Tok::Comma)) {
            j += 1;
        }
    }
    out
}

fn scan_lila_scope(text: &str, tokens: &[(Tok, u32, u32)], start: usize, end: usize, out: &mut Vec<Symbol>) {
    let mut i = start;
    while i < end {
        let tok = &tokens[i].0;
        if tok_is_kw(tok, "namespace") && i + 2 < end {
            if let (Tok::Ident(name), Tok::LBrace) = (&tokens[i + 1].0, &tokens[i + 2].0) {
                if let Some(close) = lila_match_brace(tokens, i + 2) {
                    let mut children = Vec::new();
                    scan_lila_scope(text, tokens, i + 3, close, &mut children);
                    let (sl1, sc1) = (tokens[i].1, tokens[i].2);
                    let (nl, nc) = (tokens[i + 1].1, tokens[i + 1].2);
                    let (el1, ec1) = (tokens[close].1, tokens[close].2);
                    out.push(Symbol {
                        name: name.clone(),
                        kind: 2,
                        range: Range {
                            sl: sl1.saturating_sub(1),
                            sc: sc1.saturating_sub(1),
                            el: el1.saturating_sub(1),
                            ec: ec1,
                        },
                        sel: Range {
                            sl: nl.saturating_sub(1),
                            sc: nc.saturating_sub(1),
                            el: nl.saturating_sub(1),
                            ec: nc.saturating_sub(1) + tok_len(name),
                        },
                        children,
                    });
                    i = close + 1;
                    continue;
                }
            }
        }
        if tok_is_kw(tok, "struct") && i + 2 < end {
            if let (Tok::Ident(name), Tok::LBrace) = (&tokens[i + 1].0, &tokens[i + 2].0) {
                if let Some(close) = lila_match_brace(tokens, i + 2) {
                    let (sl1, sc1) = (tokens[i].1, tokens[i].2);
                    let (nl, nc) = (tokens[i + 1].1, tokens[i + 1].2);
                    let (el1, ec1) = (tokens[close].1, tokens[close].2);
                    let children = lila_field_children(tokens, i + 2, close);
                    out.push(Symbol {
                        name: name.clone(),
                        kind: 23,
                        range: Range {
                            sl: sl1.saturating_sub(1),
                            sc: sc1.saturating_sub(1),
                            el: el1.saturating_sub(1),
                            ec: ec1,
                        },
                        sel: Range {
                            sl: nl.saturating_sub(1),
                            sc: nc.saturating_sub(1),
                            el: nl.saturating_sub(1),
                            ec: nc.saturating_sub(1) + tok_len(name),
                        },
                        children,
                    });
                    i = close + 1;
                    continue;
                }
            }
        }
        if tok_is_kw(tok, "enum") && i + 2 < end {
            if let (Tok::Ident(name), Tok::LBrace) = (&tokens[i + 1].0, &tokens[i + 2].0) {
                if let Some(close) = lila_match_brace(tokens, i + 2) {
                    let (sl1, sc1) = (tokens[i].1, tokens[i].2);
                    let (nl, nc) = (tokens[i + 1].1, tokens[i + 1].2);
                    let (el1, ec1) = (tokens[close].1, tokens[close].2);
                    let children = lila_enum_children(tokens, i + 2, close);
                    out.push(Symbol {
                        name: name.clone(),
                        kind: 10,
                        range: Range {
                            sl: sl1.saturating_sub(1),
                            sc: sc1.saturating_sub(1),
                            el: el1.saturating_sub(1),
                            ec: ec1,
                        },
                        sel: Range {
                            sl: nl.saturating_sub(1),
                            sc: nc.saturating_sub(1),
                            el: nl.saturating_sub(1),
                            ec: nc.saturating_sub(1) + tok_len(name),
                        },
                        children,
                    });
                    i = close + 1;
                    continue;
                }
            }
        }
        let fn_idx = if tok_is_kw(tok, "fn") {
            Some(i)
        } else if tok_is_kw(tok, "math") && i + 1 < end && tok_is_kw(&tokens[i + 1].0, "fn") {
            Some(i + 1)
        } else {
            None
        };
        if let Some(fi) = fn_idx {
            if fi + 1 < end {
                if let Tok::Ident(name) = &tokens[fi + 1].0 {
                    let mut o = fi + 2;
                    let mut found = None;
                    while o < end {
                        match tokens[o].0 {
                            Tok::LBrace => {
                                found = Some(o);
                                break;
                            }
                            Tok::Semi | Tok::Eof => break,
                            _ => {}
                        }
                        o += 1;
                    }
                    if let Some(open) = found {
                        if let Some(close) = lila_match_brace(tokens, open) {
                            let (fl, fc) = (tokens[fi].1, tokens[fi].2);
                            let (nl, nc) = (tokens[fi + 1].1, tokens[fi + 1].2);
                            let (el1, ec1) = (tokens[close].1, tokens[close].2);
                            out.push(Symbol {
                                name: name.clone(),
                                kind: 12,
                                range: Range {
                                    sl: fl.saturating_sub(1),
                                    sc: fc.saturating_sub(1),
                                    el: el1.saturating_sub(1),
                                    ec: ec1,
                                },
                                sel: Range {
                                    sl: nl.saturating_sub(1),
                                    sc: nc.saturating_sub(1),
                                    el: nl.saturating_sub(1),
                                    ec: nc.saturating_sub(1) + tok_len(name),
                                },
                                children: Vec::new(),
                            });
                            i = close + 1;
                            continue;
                        }
                    }
                }
            }
        }
        if tok_is_kw(tok, "global") && i + 1 < end && matches!(tokens[i + 1].0, Tok::LBrace) {
            if let Some(close) = lila_match_brace(tokens, i + 1) {
                out.extend(lila_global_decls(text, tokens, i + 1, close));
                i = close + 1;
                continue;
            }
        }
        if (tok_is_kw(tok, "entity") || tok_is_kw(tok, "pool") || tok_is_kw(tok, "mixin"))
            && i + 1 < end
        {
            if let Tok::Ident(name) = &tokens[i + 1].0 {
                let mut o = i + 2;
                let mut found = None;
                while o < end {
                    match tokens[o].0 {
                        Tok::LBrace => {
                            found = Some(o);
                            break;
                        }
                        Tok::Semi | Tok::Eof => break,
                        _ => {}
                    }
                    o += 1;
                }
                if let Some(open) = found {
                    if let Some(close) = lila_match_brace(tokens, open) {
                        let (sl1, sc1) = (tokens[i].1, tokens[i].2);
                        let (nl, nc) = (tokens[i + 1].1, tokens[i + 1].2);
                        let (el1, ec1) = (tokens[close].1, tokens[close].2);
                        let children = lila_field_children(tokens, open, close);
                        out.push(Symbol {
                            name: name.clone(),
                            kind: 5,
                            range: Range {
                                sl: sl1.saturating_sub(1),
                                sc: sc1.saturating_sub(1),
                                el: el1.saturating_sub(1),
                                ec: ec1,
                            },
                            sel: Range {
                                sl: nl.saturating_sub(1),
                                sc: nc.saturating_sub(1),
                                el: nl.saturating_sub(1),
                                ec: nc.saturating_sub(1) + tok_len(name),
                            },
                            children,
                        });
                        i = close + 1;
                        continue;
                    }
                }
            }
        }
        if matches!(tok, Tok::LBrace) {
            if let Some(close) = lila_match_brace(tokens, i) {
                i = close + 1;
                continue;
            }
        }
        i += 1;
    }
}

fn sort_symbols(syms: &mut Vec<Symbol>) {
    syms.sort_by_key(|s| (s.range.sl, s.range.sc, s.name.clone()));
    for s in syms.iter_mut() {
        sort_symbols(&mut s.children);
    }
}

fn lila_symbols(text: &str) -> Vec<Symbol> {
    let Some(tokens) = lila_tokens(text) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    scan_lila_scope(text, &tokens, 0, tokens.len(), &mut out);
    sort_symbols(&mut out);
    out
}

fn symbols_for(uri: &str, text: &str) -> Vec<Symbol> {
    match extension_of(uri) {
        Some("lua") => lua_symbols(text),
        Some("lila") => lila_symbols(text),
        _ => Vec::new(),
    }
}

fn lua_ident_at(text: &str, line: u32, ch: u32) -> Option<String> {
    let toks = lua_lex(text).ok()?;
    for t in toks {
        if t.line.saturating_sub(1) != line {
            continue;
        }
        if let LTok::Ident(s) = &t.tok {
            let c0 = t.col.saturating_sub(1);
            let len = tok_len(s);
            if ch >= c0 && ch <= c0 + len {
                return Some(s.clone());
            }
        }
    }
    None
}

fn lila_ident_at(text: &str, line: u32, ch: u32) -> Option<String> {
    let toks = lila_tokens(text)?;
    for (tok, l, c) in toks {
        if l.saturating_sub(1) != line {
            continue;
        }
        if let Tok::Ident(s) = tok {
            let c0 = c.saturating_sub(1);
            let len = tok_len(&s);
            if ch >= c0 && ch <= c0 + len {
                return Some(s);
            }
        }
    }
    None
}

fn lua_ident_span_at(text: &str, line: u32, ch: u32) -> Option<(String, Range)> {
    let toks = lua_lex(text).ok()?;
    for t in toks {
        if t.line.saturating_sub(1) != line {
            continue;
        }
        if let LTok::Ident(s) = &t.tok {
            let c0 = t.col.saturating_sub(1);
            let len = tok_len(s);
            if ch >= c0 && ch <= c0 + len {
                let range = Range {
                    sl: t.line.saturating_sub(1),
                    sc: c0,
                    el: t.line.saturating_sub(1),
                    ec: c0 + len,
                };
                return Some((s.clone(), range));
            }
        }
    }
    None
}

fn lila_ident_span_at(text: &str, line: u32, ch: u32) -> Option<(String, Range)> {
    let toks = lila_tokens(text)?;
    for (tok, l, c) in toks {
        if l.saturating_sub(1) != line {
            continue;
        }
        if let Tok::Ident(s) = tok {
            let c0 = c.saturating_sub(1);
            let len = tok_len(&s);
            if ch >= c0 && ch <= c0 + len {
                let range = Range {
                    sl: l.saturating_sub(1),
                    sc: c0,
                    el: l.saturating_sub(1),
                    ec: c0 + len,
                };
                return Some((s, range));
            }
        }
    }
    None
}

fn flatten_symbols(syms: &[Symbol], out: &mut Vec<Symbol>) {
    for s in syms {
        out.push(s.clone());
        flatten_symbols(&s.children, out);
    }
}

fn path_to_uri(p: &std::path::Path) -> String {
    let s = p.to_string_lossy();
    let mut out = String::from("file://");
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

/// Deterministic project discovery: the current document first, then every
/// other document/file of the same extension in the same directory, sorted by
/// URI. No recursive scan and no heuristics.
fn project_uris(uri: &str, docs: &HashMap<String, String>) -> Vec<String> {
    let mut out = vec![uri.to_string()];
    let Some(ext) = extension_of(uri) else {
        return out;
    };
    let mut set: BTreeSet<String> = BTreeSet::new();
    let base_dir = uri_to_path(uri).and_then(|p| p.parent().map(|x| x.to_path_buf()));
    if let Some(bd) = &base_dir {
        for (u, _) in docs {
            if u == uri || extension_of(u) != Some(ext) {
                continue;
            }
            if let Some(up) = uri_to_path(u) {
                if up.parent() == Some(bd.as_path()) {
                    set.insert(u.clone());
                }
            }
        }
        if let Ok(rd) = std::fs::read_dir(bd) {
            for ent in rd.flatten() {
                let p = ent.path();
                if p.is_file() && p.extension().and_then(|e| e.to_str()) == Some(ext) {
                    let u = path_to_uri(&p);
                    if u != uri {
                        set.insert(u);
                    }
                }
            }
        }
    }
    out.extend(set);
    out
}

fn definition_for(
    uri: &str,
    text: &str,
    line: u32,
    ch: u32,
    docs: &HashMap<String, String>,
) -> Option<(String, Range)> {
    let syms = symbols_for(uri, text);
    let ident = match extension_of(uri) {
        Some("lua") => lua_ident_at(text, line, ch),
        Some("lila") => lila_ident_at(text, line, ch),
        _ => None,
    }?;
    let mut flat = Vec::new();
    flatten_symbols(&syms, &mut flat);
    if let Some(s) = flat.iter().find(|s| s.name == ident) {
        return Some((uri.to_string(), s.range));
    }
    for u in project_uris(uri, docs) {
        if u == uri {
            continue;
        }
        let t = doc_text(docs, &u);
        let ss = symbols_for(&u, &t);
        let mut f = Vec::new();
        flatten_symbols(&ss, &mut f);
        if let Some(s) = f.iter().find(|s| s.name == ident) {
            return Some((u, s.range));
        }
    }
    None
}

// ---------------------------------------------------------------------------
// Hover + completion (reuse the real ASTs; deterministic, no scoring)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct HoverInfo {
    value: String,
    range: Range,
}

fn ty_str(t: &Ty) -> String {
    match t {
        Ty::Fixed => "fixed".to_string(),
        Ty::Bool => "bool".to_string(),
        Ty::Ang => "ang".to_string(),
        Ty::F32 => "f32".to_string(),
        Ty::F64 => "f64".to_string(),
        Ty::DD => "dd".to_string(),
        Ty::I64 => "i64".to_string(),
        Ty::U64 => "u64".to_string(),
        Ty::UInt(w) => {
            if *w == 0 {
                "u".to_string()
            } else {
                format!("u{}", w)
            }
        }
        Ty::SInt(w) => {
            if *w == 0 {
                "s".to_string()
            } else {
                format!("s{}", w)
            }
        }
        Ty::Struct(s) | Ty::Entity(s) => s.clone(),
        Ty::Vec4Fixed => "vec4fixed".to_string(),
        Ty::Vec4U8 => "vec4u8".to_string(),
        Ty::Thread(s) => format!("thread<{}>", s),
    }
}

fn unify_ty(a: &str, b: &str) -> String {
    if a.is_empty() || a == "unknown" {
        return b.to_string();
    }
    if b.is_empty() || b == "unknown" {
        return a.to_string();
    }
    if a == b {
        return a.to_string();
    }
    "fixed".to_string()
}

fn lila_parse(text: &str) -> Option<Program> {
    let (toks, atoms) = Lexer::new(text).tokenize().ok()?;
    let mut p = crate::parser::Parser::new(toks, atoms);
    p.parse_program().ok()
}

fn lila_builtin_ty(name: &str) -> Option<&'static str> {
    match name {
        "sin" | "cos" | "tan" | "asin" | "acos" | "atan2" | "abs" | "min" | "max" | "floor"
        | "ceil" | "round" | "clamp" | "sqrt" | "fixed" | "int" | "ang" | "anim" => Some("fixed"),
        "f32" => Some("f32"),
        "f64" => Some("f64"),
        "i64" => Some("i64"),
        "u64" => Some("u64"),
        "dd" => Some("dd"),
        "bool" => Some("bool"),
        "key" | "keyp" => Some("bool"),
        "rand" | "count" | "u16" => Some("u16"),
        _ => None,
    }
}

fn lila_globals_map(prog: &Program) -> HashMap<String, String> {
    let mut env = HashMap::new();
    for g in &prog.globals {
        env.insert(g.name.clone(), ty_str(&g.ty));
    }
    for a in &prog.garrs {
        env.insert(a.name.clone(), format!("[{}]", ty_str(&a.elem)));
    }
    env
}

fn lila_field_ty(prog: &Program, base: &str, field: &str) -> Option<String> {
    for s in &prog.structs {
        if s.name == base {
            if let Some(f) = s.fields.iter().find(|f| f.name == field) {
                return Some(ty_str(&f.ty));
            }
        }
    }
    for e in &prog.entities {
        if e.name == base {
            if let Some(f) = e.fields.iter().find(|f| f.name == field) {
                return Some(ty_str(&f.ty));
            }
        }
    }
    for p in &prog.pools {
        if p.name == base {
            if let Some(f) = p.fields.iter().find(|f| f.name == field) {
                return Some(ty_str(&f.ty));
            }
        }
    }
    None
}

fn lila_expr_ty(e: &Expr, env: &HashMap<String, String>, prog: &Program, depth: u32) -> String {
    if depth > 8 {
        return "unknown".to_string();
    }
    match e {
        Expr::IntLit(_) | Expr::FixLit(_) => "fixed".to_string(),
        Expr::F32Lit(_) => "f32".to_string(),
        Expr::F64Lit(_) => "f64".to_string(),
        Expr::I64Lit(_) => "i64".to_string(),
        Expr::U64Lit(_) => "u64".to_string(),
        Expr::BoolLit(_) => "bool".to_string(),
        Expr::Atom(_) => "atom".to_string(),
        Expr::Ident(n) => env.get(n).cloned().unwrap_or_else(|| "unknown".to_string()),
        Expr::Field(base, field) => {
            let bt = lila_expr_ty(base, env, prog, depth + 1);
            lila_field_ty(prog, &bt, field).unwrap_or_else(|| "unknown".to_string())
        }
        Expr::Index(base, _) => {
            if let Expr::Ident(n) = &**base {
                if let Some(t) = env.get(n) {
                    if t.starts_with('[') && t.ends_with(']') {
                        return t[1..t.len() - 1].to_string();
                    }
                }
            }
            "unknown".to_string()
        }
        Expr::Unary(crate::ast::UnOp::Neg, a) => lila_expr_ty(a, env, prog, depth + 1),
        Expr::Unary(_, _) => "bool".to_string(),
        Expr::Binary(op, a, b) => match op {
            crate::ast::BinOp::Eq
            | crate::ast::BinOp::Ne
            | crate::ast::BinOp::Lt
            | crate::ast::BinOp::Gt
            | crate::ast::BinOp::Le
            | crate::ast::BinOp::Ge
            | crate::ast::BinOp::LAnd
            | crate::ast::BinOp::LOr => "bool".to_string(),
            _ => {
                let ta = lila_expr_ty(a, env, prog, depth + 1);
                let tb = lila_expr_ty(b, env, prog, depth + 1);
                unify_ty(&ta, &tb)
            }
        },
        Expr::Ternary(_, a, b) => {
            let ta = lila_expr_ty(a, env, prog, depth + 1);
            let tb = lila_expr_ty(b, env, prog, depth + 1);
            unify_ty(&ta, &tb)
        }
        Expr::Call(name, _) => {
            if let Some(t) = lila_builtin_ty(name) {
                return t.to_string();
            }
            if let Some(f) = prog.fns.iter().find(|f| f.name == *name) {
                return lila_fn_return_ty(f, prog, depth + 1);
            }
            "unknown".to_string()
        }
        Expr::Spawn(ent, _) => ent.clone(),
        _ => "unknown".to_string(),
    }
}

fn scan_lila_returns(
    stmts: &[Stmt],
    env: &mut HashMap<String, String>,
    prog: &Program,
    depth: u32,
    out: &mut Vec<String>,
) {
    for st in stmts {
        match st {
            Stmt::At { inner, .. } => {
                scan_lila_returns(std::slice::from_ref(inner.as_ref()), env, prog, depth, out)
            }
            Stmt::Let(n, e) => {
                let ty = lila_expr_ty(e, env, prog, depth);
                env.insert(n.clone(), ty);
            }
            Stmt::Return(Some(e)) => {
                let ty = lila_expr_ty(e, env, prog, depth);
                out.push(ty);
            }
            Stmt::If(_, a, b) => {
                let mut ea = env.clone();
                let mut eb = env.clone();
                scan_lila_returns(a, &mut ea, prog, depth, out);
                scan_lila_returns(b, &mut eb, prog, depth, out);
            }
            Stmt::While(_, b) => {
                let mut eb = env.clone();
                scan_lila_returns(b, &mut eb, prog, depth, out);
            }
            Stmt::For(_, _, b) => {
                let mut eb = env.clone();
                scan_lila_returns(b, &mut eb, prog, depth, out);
            }
            Stmt::ForNum(v, _, _, b) => {
                let mut eb = env.clone();
                eb.insert(v.clone(), "u16".to_string());
                scan_lila_returns(b, &mut eb, prog, depth, out);
            }
            Stmt::Switch(_, arms, eb) => {
                for (_, body) in arms {
                    let mut e = env.clone();
                    scan_lila_returns(body, &mut e, prog, depth, out);
                }
                if let Some(b) = eb {
                    let mut e = env.clone();
                    scan_lila_returns(b, &mut e, prog, depth, out);
                }
            }
            Stmt::TryCatch { body, catch_var, catch_body } => {
                let mut e = env.clone();
                scan_lila_returns(body, &mut e, prog, depth, out);
                let mut ec = env.clone();
                ec.insert(catch_var.clone(), "unknown".to_string());
                scan_lila_returns(catch_body, &mut ec, prog, depth, out);
            }
            _ => {}
        }
    }
}

fn lila_fn_return_ty(f: &crate::ast::FnDecl, prog: &Program, depth: u32) -> String {
    if depth > 8 {
        return "unknown".to_string();
    }
    let mut env = lila_globals_map(prog);
    for (pn, ty) in &f.params {
        env.insert(pn.clone(), ty_str(ty));
    }
    let mut rets = Vec::new();
    scan_lila_returns(&f.body, &mut env, prog, depth, &mut rets);
    for r in rets {
        if r != "unknown" && r != "void" {
            return r;
        }
    }
    "void".to_string()
}

fn lila_fn_sig(f: &crate::ast::FnDecl, prog: &Program) -> String {
    let params: Vec<String> = f
        .params
        .iter()
        .map(|(n, t)| format!("{}: {}", n, ty_str(t)))
        .collect();
    let ret = lila_fn_return_ty(f, prog, 0);
    format!("fn {}({}) -> {}", f.name, params.join(", "), ret)
}

fn lila_fn_spans(tokens: &[(Tok, u32, u32)]) -> Vec<(String, usize, usize)> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < tokens.len() {
        if tok_is_kw(&tokens[i].0, "fn") && i + 1 < tokens.len() {
            if let Tok::Ident(name) = &tokens[i + 1].0 {
                let mut o = i + 2;
                let mut open = None;
                while o < tokens.len() {
                    match tokens[o].0 {
                        Tok::LBrace => {
                            open = Some(o);
                            break;
                        }
                        Tok::Semi | Tok::Eof => break,
                        _ => {}
                    }
                    o += 1;
                }
                if let Some(op) = open {
                    if let Some(cl) = lila_match_brace(tokens, op) {
                        out.push((name.clone(), i, cl));
                        i = cl + 1;
                        continue;
                    }
                }
            }
        }
        i += 1;
    }
    out
}

fn lila_fn_at(
    tokens: &[(Tok, u32, u32)],
    line: u32,
    ch: u32,
) -> Option<(String, usize, usize)> {
    let mut best: Option<(String, usize, usize, (u32, u32))> = None;
    for (name, fn_idx, close) in lila_fn_spans(tokens) {
        let (sl, sc) = (tokens[fn_idx].1.saturating_sub(1), tokens[fn_idx].2.saturating_sub(1));
        let (el, ec) = (tokens[close].1.saturating_sub(1), tokens[close].2);
        let after_start = (line, ch) >= (sl, sc);
        let before_end = (line, ch) <= (el, ec);
        if after_start && before_end {
            let span = (el - sl, ec.saturating_sub(sc));
            let take = match &best {
                None => true,
                Some((_, _, _, bspan)) => span < *bspan,
            };
            if take {
                best = Some((name, fn_idx, close, span));
            }
        }
    }
    best.map(|(n, f, c, _)| (n, f, c))
}

fn collect_lila_locals_upto(
    stmts: &[Stmt],
    upto_line: u32,
    prog: &Program,
    env: &mut HashMap<String, String>,
) {
    for st in stmts {
        let mut pos_ok = true;
        let inner = match st {
            Stmt::At { line, col, inner } => {
                let p = (line.saturating_sub(1), col.saturating_sub(1));
                if p > (upto_line, u32::MAX) {
                    pos_ok = false;
                }
                inner.as_ref()
            }
            other => other,
        };
        if !pos_ok {
            continue;
        }
        match inner {
            Stmt::Let(n, e) => {
                let ty = lila_expr_ty(e, env, prog, 0);
                env.insert(n.clone(), ty);
            }
            Stmt::If(_, a, b) => {
                let mut ea = env.clone();
                collect_lila_locals_upto(a, upto_line, prog, &mut ea);
                let mut eb = env.clone();
                collect_lila_locals_upto(b, upto_line, prog, &mut eb);
            }
            Stmt::While(_, b) | Stmt::For(_, _, b) => {
                let mut eb = env.clone();
                collect_lila_locals_upto(b, upto_line, prog, &mut eb);
            }
            Stmt::ForNum(v, _, _, b) => {
                let mut eb = env.clone();
                eb.insert(v.clone(), "u16".to_string());
                collect_lila_locals_upto(b, upto_line, prog, &mut eb);
            }
            _ => {}
        }
    }
}

fn lila_scope_locals(
    prog: &Program,
    tokens: &[(Tok, u32, u32)],
    line: u32,
    ch: u32,
) -> HashMap<String, String> {
    let mut locals = HashMap::new();
    let Some((fname, fn_idx, close)) = lila_fn_at(tokens, line, ch) else {
        return locals;
    };
    let fn_line = tokens[fn_idx].1;
    let Some(f) = prog
        .fns
        .iter()
        .find(|f| f.name == fname && f.line == fn_line)
    else {
        return locals;
    };
    let mut env = lila_globals_map(prog);
    for (pn, ty) in &f.params {
        let t = ty_str(ty);
        env.insert(pn.clone(), t.clone());
        locals.insert(pn.clone(), t);
    }
    // Stop at the cursor, not at the end of the function (tokens hold columns).
    let _ = close;
    let mut before = Vec::new();
    collect_lila_locals_at(
        &f.body,
        line,
        ch,
        prog,
        &mut env,
        &mut before,
    );
    for (n, t) in before {
        locals.insert(n, t);
    }
    locals
}

fn collect_lila_locals_at(
    stmts: &[Stmt],
    upto_line: u32,
    upto_ch: u32,
    prog: &Program,
    env: &mut HashMap<String, String>,
    out: &mut Vec<(String, String)>,
) {
    for st in stmts {
        let mut pos = (0u32, 0u32);
        let inner = match st {
            Stmt::At { line, col, inner } => {
                pos = (line.saturating_sub(1), col.saturating_sub(1));
                inner.as_ref()
            }
            other => other,
        };
        if pos > (upto_line, upto_ch) {
            continue;
        }
        match inner {
            Stmt::Let(n, e) => {
                let ty = lila_expr_ty(e, env, prog, 0);
                env.insert(n.clone(), ty.clone());
                out.push((n.clone(), ty));
            }
            Stmt::If(_, a, b) => {
                let mut ea = env.clone();
                collect_lila_locals_at(a, upto_line, upto_ch, prog, &mut ea, out);
                let mut eb = env.clone();
                collect_lila_locals_at(b, upto_line, upto_ch, prog, &mut eb, out);
            }
            Stmt::While(_, b) | Stmt::For(_, _, b) => {
                let mut eb = env.clone();
                collect_lila_locals_at(b, upto_line, upto_ch, prog, &mut eb, out);
            }
            Stmt::ForNum(v, _, _, b) => {
                let mut eb = env.clone();
                eb.insert(v.clone(), "u16".to_string());
                out.push((v.clone(), "u16".to_string()));
                collect_lila_locals_at(b, upto_line, upto_ch, prog, &mut eb, out);
            }
            _ => {}
        }
    }
}

fn lila_hover_value(
    text: &str,
    ident: &str,
    line: u32,
    ch: u32,
    prog: &Program,
    tokens: &[(Tok, u32, u32)],
) -> Option<String> {
    let locals = lila_scope_locals(prog, tokens, line, ch);
    let globals = lila_globals_map(prog);
    let ty = locals
        .get(ident)
        .cloned()
        .or_else(|| globals.get(ident).cloned());
    if let Some(ty) = ty {
        let value = format!("{}: {}", ident, ty);
        return Some(value);
    }
    if let Some(f) = prog.fns.iter().find(|f| f.name == ident) {
        return Some(lila_fn_sig(f, prog));
    }
    if let Some(s) = prog.structs.iter().find(|s| s.name == ident) {
        return Some(format!("struct {}", s.name));
    }
    for s in &prog.structs {
        if let Some(f) = s.fields.iter().find(|f| f.name == ident) {
            return Some(format!("{}: {}", ident, ty_str(&f.ty)));
        }
    }
    for e in &prog.entities {
        if let Some(f) = e.fields.iter().find(|f| f.name == ident) {
            return Some(format!("{}: {}", ident, ty_str(&f.ty)));
        }
    }
    for p in &prog.pools {
        if let Some(f) = p.fields.iter().find(|f| f.name == ident) {
            return Some(format!("{}: {}", ident, ty_str(&f.ty)));
        }
    }
    let _ = text;
    None
}

fn lua_enclosing_fn(
    tokens: &[front::lua_lex::Token],
    line0: u32,
    ch: u32,
) -> Option<(usize, usize)> {
    let mut best: Option<(usize, usize, (u32, u32))> = None;
    let mut i = 0;
    while i < tokens.len() {
        if matches!(tokens[i].tok, LTok::Kw("function")) {
            let sl = tokens[i].line.saturating_sub(1);
            let sc = tokens[i].col.saturating_sub(1);
            if let Some((el, ec)) = lua_block_end(tokens, i) {
                if (line0, ch) >= (sl, sc) && (line0, ch) <= (el, ec) {
                    let span = (el - sl, ec.saturating_sub(sc));
                    let take = match &best {
                        None => true,
                        Some((_, _, bspan)) => span < *bspan,
                    };
                    if take {
                        best = Some((i, tokens.len(), span));
                    }
                }
            }
        }
        i += 1;
    }
    best.map(|(i, _, _)| (i, i))
}

fn lua_scope_locals(
    text: &str,
    line: u32,
    ch: u32,
) -> HashMap<String, String> {
    let mut locals = HashMap::new();
    let Ok(tokens) = lua_lex(text) else {
        return locals;
    };
    let Some((fn_idx, _)) = lua_enclosing_fn(&tokens, line, ch) else {
        return locals;
    };
    let mut i = fn_idx + 1;
    // Function name + parameter list.
    if i < tokens.len() && matches!(tokens[i].tok, LTok::Ident(_)) {
        i += 1;
    }
    if i < tokens.len() && matches!(tokens[i].tok, LTok::Sym("(")) {
        i += 1;
        while i < tokens.len() && !matches!(tokens[i].tok, LTok::Sym(")")) {
            if let LTok::Ident(p) = &tokens[i].tok {
                locals.insert(p.clone(), "number(f32)".to_string());
            }
            i += 1;
        }
        if i < tokens.len() {
            i += 1;
        }
    }
    let mut j = i;
    while j < tokens.len() {
        let (l0, c0) = (tokens[j].line.saturating_sub(1), tokens[j].col.saturating_sub(1));
        if (l0, c0) > (line, ch) {
            break;
        }
        if matches!(tokens[j].tok, LTok::Kw("local"))
            && j + 1 < tokens.len()
            && matches!(tokens[j + 1].tok, LTok::Ident(_))
        {
            let mut names = Vec::new();
            let mut k = j + 1;
            while k < tokens.len() {
                match &tokens[k].tok {
                    LTok::Ident(n) => {
                        names.push(n.clone());
                        k += 1;
                        if matches!(tokens.get(k).map(|t| &t.tok), Some(LTok::Sym(","))) {
                            k += 1;
                            continue;
                        }
                    }
                    _ => {}
                }
                break;
            }
            let mut ty = "unknown".to_string();
            if k < tokens.len() && matches!(tokens[k].tok, LTok::Sym("=")) {
                if let Some(t) = tokens.get(k + 1) {
                    ty = match &t.tok {
                        LTok::Num(_) => "number(f32)".to_string(),
                        LTok::Str(_) => "string".to_string(),
                        LTok::Kw("true") | LTok::Kw("false") => "bool".to_string(),
                        LTok::Kw("nil") => "nil".to_string(),
                        _ => "unknown".to_string(),
                    };
                }
            }
            if tokens
                .get(k + 1)
                .map(|t| matches!(t.tok, LTok::Kw("function")))
                .unwrap_or(false)
            {
                j = k;
                continue;
            }
            for n in names {
                locals.insert(n, ty.clone());
            }
            j = k;
        }
        j += 1;
    }
    locals
}

fn lua_hover_value(text: &str, ident: &str, line: u32, ch: u32) -> Option<String> {
    let prog = front::lua::parse(text).ok()?;
    let types = front::lua::infer(&prog).ok();
    if let Ok(tokens) = lua_lex(text) {
        let metas = lua_collect_metas(text, &prog, &tokens);
        let mut ids: Vec<usize> = metas
            .values()
            .filter(|m| m.name.as_deref() == Some(ident))
            .map(|m| m.id)
            .collect();
        ids.sort_by_key(|id| {
            let m = &metas[id];
            let t = &tokens[m.fidx];
            (t.line, t.col, *id)
        });
        if let Some(f) = ids
            .first()
            .and_then(|id| prog.funcs.iter().find(|f| f.id == *id))
        {
            let params: Vec<String> = f
                .params
                .iter()
                .enumerate()
                .map(|(i, p)| {
                    let ty = types
                        .as_ref()
                        .and_then(|t| t.params.get(&f.id))
                        .and_then(|v| v.get(i))
                        .map(|t| t.name())
                        .unwrap_or_else(|| "number(f32)".to_string());
                    format!("{}: {}", p, ty)
                })
                .collect();
            let ret = types
                .as_ref()
                .and_then(|t| t.rets.get(&f.id))
                .map(|t| t.name())
                .unwrap_or_else(|| "number(f32)".to_string());
            return Some(format!("function {}({}) -> {}", ident, params.join(", "), ret));
        }
    }
    let locals = lua_scope_locals(text, line, ch);
    if let Some(ty) = locals.get(ident) {
        return Some(format!("{}: {}", ident, ty));
    }
    if let Some(ty) = types.as_ref().and_then(|t| t.globals.get(ident)) {
        return Some(format!("{}: {}", ident, ty.name()));
    }
    None
}

fn hover_for(
    uri: &str,
    text: &str,
    line: u32,
    ch: u32,
    docs: &HashMap<String, String>,
) -> Option<HoverInfo> {
    match extension_of(uri)? {
        "lila" => {
            let (ident, range) = lila_ident_span_at(text, line, ch)?;
            let tokens = lila_tokens(text)?;
            if let Some(prog) = lila_parse(text) {
                if let Some(value) = lila_hover_value(text, &ident, line, ch, &prog, &tokens) {
                    return Some(HoverInfo { value, range });
                }
            }
            for u in project_uris(uri, docs) {
                if u == uri {
                    continue;
                }
                let t = doc_text(docs, &u);
                if let (Some(prog), Some(toks)) = (lila_parse(&t), lila_tokens(&t)) {
                    if let Some(value) =
                        lila_hover_value(&t, &ident, u32::MAX, u32::MAX, &prog, &toks)
                    {
                        return Some(HoverInfo { value, range });
                    }
                }
            }
            None
        }
        "lua" => {
            let (ident, range) = lua_ident_span_at(text, line, ch)?;
            if let Some(value) = lua_hover_value(text, &ident, line, ch) {
                return Some(HoverInfo { value, range });
            }
            for u in project_uris(uri, docs) {
                if u == uri {
                    continue;
                }
                let t = doc_text(docs, &u);
                if let Some(value) = lua_hover_value(&t, &ident, u32::MAX, u32::MAX) {
                    return Some(HoverInfo { value, range });
                }
            }
            None
        }
        _ => None,
    }
}

fn completion_for(
    uri: &str,
    text: &str,
    line: u32,
    ch: u32,
    docs: &HashMap<String, String>,
) -> Vec<(String, u32, Option<String>)> {
    let mut map: BTreeMap<String, (u32, Option<String>)> = BTreeMap::new();
    match extension_of(uri) {
        Some("lila") => {
            if let (Some(prog), Some(tokens)) = (lila_parse(text), lila_tokens(text)) {
                for (n, ty) in lila_scope_locals(&prog, &tokens, line, ch) {
                    map.insert(n, (6, Some(ty)));
                }
            }
            for u in project_uris(uri, docs) {
                let t = if u == uri { text.to_string() } else { doc_text(docs, &u) };
                let syms = symbols_for(&u, &t);
                let mut flat = Vec::new();
                flatten_symbols(&syms, &mut flat);
                for s in flat {
                    map.entry(s.name).or_insert((s.kind, None));
                }
            }
        }
        Some("lua") => {
            for (n, ty) in lua_scope_locals(text, line, ch) {
                map.insert(n, (6, Some(ty)));
            }
            for u in project_uris(uri, docs) {
                let t = if u == uri { text.to_string() } else { doc_text(docs, &u) };
                let syms = symbols_for(&u, &t);
                let mut flat = Vec::new();
                flatten_symbols(&syms, &mut flat);
                for s in flat {
                    if s.name.starts_with('<') {
                        continue;
                    }
                    map.entry(s.name).or_insert((s.kind, None));
                }
            }
        }
        _ => {}
    }
    map.into_iter().map(|(k, (kind, detail))| (k, kind, detail)).collect()
}

fn completion_item_json(label: &str, kind: u32, detail: Option<&str>) -> String {
    let mut out = format!("{{\"label\":{},\"kind\":{}", json_str(label), kind);
    if let Some(d) = detail {
        out.push_str(&format!(",\"detail\":{}", json_str(d)));
    }
    out.push('}');
    out
}

// ---------------------------------------------------------------------------
// Document access + URI helpers
// ---------------------------------------------------------------------------

fn uri_to_path(uri: &str) -> Option<std::path::PathBuf> {
    let rest = uri.strip_prefix("file://")?;
    let rest = rest.split('?').next().unwrap_or(rest);
    let bytes = rest.as_bytes();
    let mut out: Vec<u8> = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hex = |b: u8| -> Option<u8> {
                match b {
                    b'0'..=b'9' => Some(b - b'0'),
                    b'a'..=b'f' => Some(b - b'a' + 10),
                    b'A'..=b'F' => Some(b - b'A' + 10),
                    _ => None,
                }
            };
            if let (Some(h), Some(l)) = (hex(bytes[i + 1]), hex(bytes[i + 2])) {
                out.push(h * 16 + l);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    Some(std::path::PathBuf::from(String::from_utf8_lossy(&out).into_owned()))
}

fn doc_text(docs: &HashMap<String, String>, uri: &str) -> String {
    if let Some(t) = docs.get(uri) {
        return t.clone();
    }
    uri_to_path(uri)
        .and_then(|p| std::fs::read_to_string(p).ok())
        .unwrap_or_default()
}

fn uri_of(params: &Json) -> Option<&str> {
    params
        .get("textDocument")
        .and_then(|td| td.get("uri"))
        .and_then(Json::as_str)
}

fn position_of(params: &Json) -> Option<(u32, u32)> {
    let pos = params.get("position")?;
    let line = pos.get("line")?.as_u32()?;
    let ch = pos.get("character")?.as_u32()?;
    Some((line, ch))
}

// ---------------------------------------------------------------------------
// Server loop
// ---------------------------------------------------------------------------

pub fn run_stdio() -> i32 {
    let stdin = std::io::stdin();
    let mut input = stdin.lock();
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    let mut docs: HashMap<String, String> = HashMap::new();
    let mut shutdown_received = false;

    loop {
        match read_frame(&mut input) {
            Frame::Eof => return if shutdown_received { 0 } else { 1 },
            Frame::Bad(e) => {
                send_error(
                    &mut out,
                    None,
                    -32700,
                    &format!("E_LSP_BAD_FRAME: {}", e),
                );
                continue;
            }
            Frame::Body(body) => {
                let text = match String::from_utf8(body) {
                    Ok(t) => t,
                    Err(_) => {
                        send_error(
                            &mut out,
                            None,
                            -32700,
                            "E_LSP_BAD_JSON: body is not valid UTF-8",
                        );
                        continue;
                    }
                };
                let msg = match parse_json(&text) {
                    Ok(v) => v,
                    Err(e) => {
                        send_error(
                            &mut out,
                            None,
                            -32700,
                            &format!("E_LSP_BAD_JSON: {}", e),
                        );
                        continue;
                    }
                };
                if !msg.is_obj() {
                    send_error(
                        &mut out,
                        None,
                        -32600,
                        "E_LSP_BAD_REQUEST: top-level JSON value must be an object",
                    );
                    continue;
                }
                let id = msg.get("id");
                if let Some(j) = msg.get("jsonrpc") {
                    if j.as_str() != Some("2.0") {
                        send_error(
                            &mut out,
                            id,
                            -32600,
                            "E_LSP_BAD_REQUEST: jsonrpc must be \"2.0\"",
                        );
                        continue;
                    }
                }
                let Some(method) = msg.get("method").and_then(Json::as_str) else {
                    send_error(
                        &mut out,
                        id,
                        -32600,
                        "E_LSP_BAD_REQUEST: missing or non-string method",
                    );
                    continue;
                };
                let params = msg.get("params");
                match method {
                    "initialize" => {
                        let result = "{\"capabilities\":{\"textDocumentSync\":1,\"documentSymbolProvider\":true,\"definitionProvider\":true,\"hoverProvider\":true,\"completionProvider\":{\"resolveProvider\":false,\"triggerCharacters\":[\".\",\":\"]}},\"serverInfo\":{\"name\":\"lilac-lsp\",\"version\":\"1.0.0\"}}";
                        send_result(&mut out, id, result);
                    }
                    "initialized" => {}
                    "shutdown" => {
                        shutdown_received = true;
                        send_result(&mut out, id, "null");
                    }
                    "exit" => {
                        let _ = out.flush();
                        return if shutdown_received { 0 } else { 1 };
                    }
                    "textDocument/didOpen" => {
                        let uri = params.and_then(uri_of).map(|s| s.to_string());
                        let text = params
                            .and_then(|p| p.get("textDocument"))
                            .and_then(|td| td.get("text"))
                            .and_then(Json::as_str)
                            .map(|s| s.to_string());
                        match (uri, text) {
                            (Some(uri), Some(text)) => {
                                let diags = diagnostics_for(&uri, &text);
                                docs.insert(uri.clone(), text);
                                send_diagnostics(&mut out, &uri, &diags);
                            }
                            _ => send_error(
                                &mut out,
                                id,
                                -32600,
                                "E_LSP_BAD_REQUEST: didOpen needs textDocument.uri and textDocument.text",
                            ),
                        }
                    }
                    "textDocument/didChange" => {
                        let uri = params.and_then(uri_of).map(|s| s.to_string());
                        let text = params
                            .and_then(|p| p.get("contentChanges"))
                            .and_then(Json::as_arr)
                            .and_then(|a| a.last())
                            .and_then(|c| c.get("text"))
                            .and_then(Json::as_str)
                            .map(|s| s.to_string());
                        match (uri, text) {
                            (Some(uri), Some(text)) => {
                                let diags = diagnostics_for(&uri, &text);
                                docs.insert(uri.clone(), text);
                                send_diagnostics(&mut out, &uri, &diags);
                            }
                            _ => send_error(
                                &mut out,
                                id,
                                -32600,
                                "E_LSP_BAD_REQUEST: didChange needs textDocument.uri and contentChanges[].text",
                            ),
                        }
                    }
                    "textDocument/didClose" => {
                        let Some(uri) = params.and_then(uri_of).map(|s| s.to_string()) else {
                            send_error(
                                &mut out,
                                id,
                                -32600,
                                "E_LSP_BAD_REQUEST: didClose needs textDocument.uri",
                            );
                            continue;
                        };
                        docs.remove(&uri);
                        send_diagnostics(&mut out, &uri, &[]);
                    }
                    "textDocument/documentSymbol" => {
                        let Some(uri) = params.and_then(uri_of).map(|s| s.to_string()) else {
                            send_error(
                                &mut out,
                                id,
                                -32600,
                                "E_LSP_BAD_REQUEST: documentSymbol needs textDocument.uri",
                            );
                            continue;
                        };
                        let text = doc_text(&docs, &uri);
                        let syms = symbols_for(&uri, &text);
                        let items: Vec<String> = syms.iter().map(symbol_json).collect();
                        send_result(&mut out, id, &format!("[{}]", items.join(",")));
                    }
                    "textDocument/definition" => {
                        let uri = params.and_then(uri_of).map(|s| s.to_string());
                        let pos = params.and_then(position_of);
                        match (uri, pos) {
                            (Some(uri), Some((line, ch))) => {
                                let text = doc_text(&docs, &uri);
                                let result = match definition_for(&uri, &text, line, ch, &docs) {
                                    Some((target_uri, range)) => format!(
                                        "{{\"uri\":{},\"range\":{}}}",
                                        json_str(if target_uri.is_empty() { &uri } else { &target_uri }),
                                        range_json(&range)
                                    ),
                                    None => "null".to_string(),
                                };
                                send_result(&mut out, id, &result);
                            }
                            _ => send_error(
                                &mut out,
                                id,
                                -32600,
                                "E_LSP_BAD_REQUEST: definition needs textDocument.uri and position {line, character}",
                            ),
                        }
                    }
                    "textDocument/hover" => {
                        let uri = params.and_then(uri_of).map(|s| s.to_string());
                        let pos = params.and_then(position_of);
                        match (uri, pos) {
                            (Some(uri), Some((line, ch))) => {
                                let text = doc_text(&docs, &uri);
                                let result = match hover_for(&uri, &text, line, ch, &docs) {
                                    Some(h) => format!(
                                        "{{\"contents\":{{\"kind\":\"plaintext\",\"value\":{}}},\"range\":{}}}",
                                        json_str(&h.value),
                                        range_json(&h.range)
                                    ),
                                    None => "null".to_string(),
                                };
                                send_result(&mut out, id, &result);
                            }
                            _ => send_error(
                                &mut out,
                                id,
                                -32600,
                                "E_LSP_BAD_REQUEST: hover needs textDocument.uri and position {line, character}",
                            ),
                        }
                    }
                    "textDocument/completion" => {
                        let uri = params.and_then(uri_of).map(|s| s.to_string());
                        let pos = params.and_then(position_of);
                        match (uri, pos) {
                            (Some(uri), Some((line, ch))) => {
                                let text = doc_text(&docs, &uri);
                                let items: Vec<String> = completion_for(&uri, &text, line, ch, &docs)
                                    .iter()
                                    .map(|(label, kind, detail)| {
                                        completion_item_json(label, *kind, detail.as_deref())
                                    })
                                    .collect();
                                send_result(&mut out, id, &format!("[{}]", items.join(",")));
                            }
                            _ => send_error(
                                &mut out,
                                id,
                                -32600,
                                "E_LSP_BAD_REQUEST: completion needs textDocument.uri and position {line, character}",
                            ),
                        }
                    }
                    other => {
                        send_error(
                            &mut out,
                            id,
                            -32601,
                            &format!("E_LSP_UNKNOWN_METHOD: unknown method '{}'", other),
                        );
                    }
                }
            }
        }
    }
}
