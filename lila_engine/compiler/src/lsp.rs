//! Slice 15d: LSP server for the Lua/Lila front ends (`lilac lsp --stdio`).
//!
//! JSON-RPC 2.0 over stdin/stdout with `Content-Length` framing. Diagnostics
//! come from the real front ends: `front::lua::compile_lua` (lexer, parser,
//! inference, lowering and the LILA-SSA verifier) for `.lua`, and the LILA
//! lexer/parser for `.lila`. No second parser, no duplicated error strings.

use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};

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
    format!(
        "{{\"name\":{},\"kind\":{},\"range\":{},\"selectionRange\":{}}}",
        json_str(&s.name),
        s.kind,
        range_json(&s.range),
        range_json(&s.sel)
    )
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

fn lua_symbols(text: &str) -> Vec<Symbol> {
    let Ok(tokens) = lua_lex(text) else {
        return Vec::new();
    };
    let Ok(prog) = front::lua::parse(text) else {
        return Vec::new();
    };
    let mut out: Vec<Symbol> = Vec::new();
    for f in &prog.funcs {
        let Some(name) = &f.name else { continue };
        let Some(start_idx) = tokens
            .iter()
            .position(|t| t.line == f.pos.line && t.col == f.pos.col)
        else {
            continue;
        };
        let name_idx = tokens
            .iter()
            .enumerate()
            .skip(start_idx)
            .find(|(_, t)| matches!(&t.tok, LTok::Ident(s) if s == name))
            .map(|(i, _)| i)
            .unwrap_or(start_idx);
        let nt = &tokens[name_idx];
        let sl = f.pos.line.saturating_sub(1);
        let sc = f.pos.col.saturating_sub(1);
        let (el, ec) = lua_block_end(&tokens, start_idx).unwrap_or_else(|| {
            let line = lua_lex_end_line(text, sl);
            (line, line_end_char(text, line))
        });
        let nsc = nt.col.saturating_sub(1);
        let sel = Range {
            sl: nt.line.saturating_sub(1),
            sc: nsc,
            el: nt.line.saturating_sub(1),
            ec: nsc + tok_len(name),
        };
        out.push(Symbol {
            name: name.clone(),
            kind: 12,
            range: Range { sl, sc, el, ec },
            sel,
        });
    }
    // Top-level global assignments in main (`x = ...`, `x, y = ...`).
    for st in &prog.main {
        let front::lua::LStmt::Assign(targets, _) = st else {
            continue;
        };
        for t in targets {
            let front::lua::LExpr::Ident(name) = &t.k else {
                continue;
            };
            let sl = t.pos.line.saturating_sub(1);
            let sc = t.pos.col.saturating_sub(1);
            let ec = line_end_char(text, sl).max(sc + tok_len(name));
            out.push(Symbol {
                name: name.clone(),
                kind: 13,
                range: Range { sl, sc, el: sl, ec },
                sel: Range { sl, sc, el: sl, ec: sc + tok_len(name) },
            });
        }
    }
    out.sort_by_key(|s| (s.range.sl, s.range.sc, s.name.clone()));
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

fn lila_syms_from_tokens(text: &str, tokens: &[(Tok, u32, u32)]) -> Vec<Symbol> {
    let mut out: Vec<Symbol> = Vec::new();
    let mut parser = match Lexer::new(text).tokenize() {
        Ok((toks, atoms)) => crate::parser::Parser::new(toks, atoms),
        Err(_) => return out,
    };
    let prog = match parser.parse_program() {
        Ok(p) => p,
        Err(_) => return out,
    };
    // Top-level functions: token `fn` followed by the declared name.
    for f in &prog.fns {
        let name = &f.name;
        let Some(name_idx) = tokens.iter().enumerate().position(|(i, (tok, line, _))| {
            i > 0
                && *line == f.line
                && matches!(tok, Tok::Ident(s) if s == name)
                && matches!(&tokens[i - 1].0, Tok::Ident(k) if k == "fn")
        }) else {
            continue;
        };
        let (_, nl, nc) = tokens[name_idx];
        let fn_idx = name_idx - 1;
        let (_, fl, fc) = tokens[fn_idx];
        // Find the matching closing brace for the fn body.
        let mut depth: i32 = 0;
        let mut seen_open = false;
        let mut end = None;
        for (tok, l, c) in tokens.iter().skip(name_idx + 1) {
            match tok {
                Tok::LBrace => {
                    depth += 1;
                    seen_open = true;
                }
                Tok::RBrace if seen_open => {
                    depth -= 1;
                    if depth == 0 {
                        end = Some((*l - 1, *c - 1 + 1));
                        break;
                    }
                }
                _ => {}
            }
        }
        let (el, ec) = end.unwrap_or_else(|| (fl.saturating_sub(1), line_end_char(text, fl.saturating_sub(1))));
        out.push(Symbol {
            name: name.clone(),
            kind: 12,
            range: Range {
                sl: fl.saturating_sub(1),
                sc: fc.saturating_sub(1),
                el,
                ec,
            },
            sel: Range {
                sl: nl.saturating_sub(1),
                sc: nc.saturating_sub(1),
                el: nl.saturating_sub(1),
                ec: nc.saturating_sub(1) + tok_len(name),
            },
        });
    }
    // Globals declared inside top-level `global { ... }` blocks.
    let mut allowed: HashSet<String> = HashSet::new();
    for g in &prog.globals {
        allowed.insert(g.name.clone());
    }
    for a in &prog.garrs {
        allowed.insert(a.name.clone());
    }
    let mut seen_names: HashSet<String> = HashSet::new();
    let n = tokens.len();
    let mut i = 0usize;
    while i + 1 < n {
        if matches!(&tokens[i].0, Tok::Ident(k) if k == "global")
            && matches!(tokens[i + 1].0, Tok::LBrace)
        {
            let mut j = i + 2;
            let mut depth = 1i32;
            while j < n && depth > 0 {
                match &tokens[j].0 {
                    Tok::LBrace => depth += 1,
                    Tok::RBrace => depth -= 1,
                    _ => {}
                }
                if depth == 1 {
                    if let Tok::Ident(k) = &tokens[j].0 {
                        if k == "arr" {
                            let mut k_idx = j + 1;
                            let mut last_ident: Option<usize> = None;
                            while k_idx < n && !matches!(tokens[k_idx].0, Tok::Semi) {
                                if matches!(tokens[k_idx].0, Tok::RBrace) {
                                    break;
                                }
                                if matches!(tokens[k_idx].0, Tok::Ident(_)) {
                                    last_ident = Some(k_idx);
                                }
                                k_idx += 1;
                            }
                            if let Some(ni) = last_ident {
                                if let Tok::Ident(gname) = &tokens[ni].0 {
                                    let gname = gname.clone();
                                    if allowed.contains(&gname) && seen_names.insert(gname.clone()) {
                                        let (_, l, c) = tokens[ni];
                                        let sl = l - 1;
                                        let sc = c - 1;
                                        out.push(Symbol {
                                            name: gname.clone(),
                                            kind: 13,
                                            range: Range {
                                                sl,
                                                sc,
                                                el: sl,
                                                ec: line_end_char(text, sl).max(sc + tok_len(&gname)),
                                            },
                                            sel: Range {
                                                sl,
                                                sc,
                                                el: sl,
                                                ec: sc + tok_len(&gname),
                                            },
                                        });
                                    }
                                }
                            }
                        } else if matches!(tokens.get(j + 1).map(|t| &t.0), Some(Tok::Colon)) {
                            let gname = k.clone();
                            if allowed.contains(&gname) && seen_names.insert(gname.clone()) {
                                let (_, l, c) = tokens[j];
                                let sl = l - 1;
                                let sc = c - 1;
                                out.push(Symbol {
                                    name: gname.clone(),
                                    kind: 13,
                                    range: Range {
                                        sl,
                                        sc,
                                        el: sl,
                                        ec: line_end_char(text, sl).max(sc + tok_len(&gname)),
                                    },
                                    sel: Range {
                                        sl,
                                        sc,
                                        el: sl,
                                        ec: sc + tok_len(&gname),
                                    },
                                });
                            }
                        }
                    }
                }
                j += 1;
            }
            i = j;
            continue;
        }
        i += 1;
    }
    out.sort_by_key(|s| (s.range.sl, s.range.sc, s.name.clone()));
    out
}

fn lila_symbols(text: &str) -> Vec<Symbol> {
    let Some(tokens) = lila_tokens(text) else {
        return Vec::new();
    };
    lila_syms_from_tokens(text, &tokens)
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

fn definition_for(uri: &str, text: &str, line: u32, ch: u32) -> Option<(String, Range)> {
    let syms = symbols_for(uri, text);
    let ident = match extension_of(uri) {
        Some("lua") => lua_ident_at(text, line, ch),
        Some("lila") => lila_ident_at(text, line, ch),
        _ => None,
    }?;
    syms.into_iter()
        .find(|s| s.name == ident)
        .map(|s| (s.name, s.range))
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
                        let result = "{\"capabilities\":{\"textDocumentSync\":1,\"documentSymbolProvider\":true,\"definitionProvider\":true},\"serverInfo\":{\"name\":\"lilac-lsp\",\"version\":\"1.0.0\"}}";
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
                                let result = match definition_for(&uri, &text, line, ch) {
                                    Some((_name, range)) => format!(
                                        "{{\"uri\":{},\"range\":{}}}",
                                        json_str(&uri),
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
