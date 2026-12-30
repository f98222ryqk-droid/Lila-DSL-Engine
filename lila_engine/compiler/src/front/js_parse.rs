//! Slice A12.1: JavaScript parse front end for the LILA-SSA pipeline.
//!
//! This is the first stage of the new Rust Turbo Rush front end. It lexes a
//! whole browser JavaScript page script (including regex literals, template
//! strings, object literals, try/catch, async/await, spread and destructuring)
//! and builds a complete syntax tree. Every parsed node is counted, so the
//! slice gate can compare the parse coverage against the Acorn reference
//! inventory and prove that no top-level function, statement or expression was
//! skipped or dropped.
//!
//! Lowering to LILA-SSA is the next slice. Any construct this parser does not
//! understand is a loud named rejection (`E_JS_*`), never a silent skip.

#![allow(dead_code)]

mod lower;
mod lower_legacy;
mod dom_html;
pub use lower::{extract_inline_script, HostCallSite, LowerReport};

/// Slice A12.4: the typed `jsrt` lowering path is selected with
/// `LILA_JS_JSRT=1`. The default remains the A12.2/A12.3 lowering whose
/// LILA-SSA statistics are pinned by the earlier slice gates.
fn jsrt_lowering() -> bool {
    matches!(std::env::var("LILA_JS_JSRT").ok().as_deref(), Some("1") | Some("true"))
}
pub fn lower_script_to_lila(path: &str, text: &str) -> Result<(String, LowerReport), String> {
    if jsrt_lowering() { lower::lower_script_to_lila(path, text) } else { lower_legacy::lower_script_to_lila(path, text) }
}
pub fn lower_html_to_lila(path: &str, html: &str) -> Result<(String, LowerReport), String> {
    if jsrt_lowering() { lower::lower_html_to_lila(path, html) } else { lower_legacy::lower_html_to_lila(path, html) }
}

use std::collections::BTreeMap;

// ============================================================================
// 1. Tokens and lexer
// ============================================================================

#[derive(Clone, Debug, PartialEq)]
enum JTok {
    Ident(String),
    Int(String),
    Float(String),
    Str(String),
    Template(String),
    Regex(String, String),
    Punct(&'static str),
    Eof,
}

#[derive(Clone, Debug)]
struct LexTok {
    tok: JTok,
    line: u32,
    col: u32,
}

const PUNCTS: &[&str] = &[
    ">>>=", "...", "**=", "===", "!==", ">>>", "<<=", ">>=", "&&=", "||=", "??=",
    "=>", "==", "!=", "<=", ">=", "&&", "||", "??", "?.", "++", "--", "+=", "-=", "*=",
    "/=", "%=", "&=", "|=", "^=", "**", "<<", ">>", "(", ")", "{", "}", "[", "]", ";",
    ",", ":", ".", "?", "!", "~", "+", "-", "*", "/", "%", "<", ">", "=", "&", "|", "^",
];

struct Lexer<'a> {
    src: &'a [u8],
    pos: usize,
    line: u32,
    col: u32,
    regex_after: bool,
}

impl<'a> Lexer<'a> {
    fn new(src: &'a str) -> Self {
        Lexer { src: src.as_bytes(), pos: 0, line: 1, col: 1, regex_after: true }
    }
    fn peek(&self) -> u8 {
        *self.src.get(self.pos).unwrap_or(&0)
    }
    fn peek_at(&self, n: usize) -> u8 {
        *self.src.get(self.pos + n).unwrap_or(&0)
    }
    fn bump(&mut self) -> u8 {
        let c = self.peek();
        self.pos += 1;
        if c == b'\n' {
            self.line += 1;
            self.col = 1;
        } else if c != 0 {
            self.col += 1;
        }
        c
    }
    fn err(&self, code: &str, msg: &str) -> String {
        format!("front/js-parse line {}:{}: E_JS_{}: {}", self.line, self.col, code, msg)
    }
    fn skip_trivia(&mut self) -> Result<(), String> {
        loop {
            let c = self.peek();
            if c == b' ' || c == b'\t' || c == b'\r' || c == b'\n' || c == 0x0b || c == 0x0c {
                self.bump();
            } else if c == b'/' && self.peek_at(1) == b'/' {
                while self.pos < self.src.len() && self.peek() != b'\n' {
                    self.bump();
                }
            } else if c == b'/' && self.peek_at(1) == b'*' {
                let (l, c0) = (self.line, self.col);
                self.bump();
                self.bump();
                let mut closed = false;
                while self.pos < self.src.len() {
                    if self.peek() == b'*' && self.peek_at(1) == b'/' {
                        self.bump();
                        self.bump();
                        closed = true;
                        break;
                    }
                    self.bump();
                }
                if !closed {
                    return Err(format!("front/js-parse line {}:{}: E_JS_LEX: unterminated block comment", l, c0));
                }
            } else {
                return Ok(());
            }
        }
    }
    fn is_ident_start(c: u8) -> bool {
        c.is_ascii_alphabetic() || c == b'_' || c == b'$'
    }
    fn is_ident_cont(c: u8) -> bool {
        c.is_ascii_alphanumeric() || c == b'_' || c == b'$'
    }
    fn bump_char(&mut self, out: &mut String) {
        let start = self.pos;
        if self.pos >= self.src.len() {
            return;
        }
        self.bump();
        while self.pos < self.src.len() && (self.peek() & 0xC0) == 0x80 {
            self.bump();
        }
        out.push_str(std::str::from_utf8(&self.src[start..self.pos]).unwrap_or(""));
    }
    fn lex_string(&mut self, quote: u8) -> Result<String, String> {
        let (l, c0) = (self.line, self.col);
        self.bump();
        let mut out = String::new();
        while self.pos < self.src.len() {
            let c = self.peek();
            if c == quote {
                self.bump();
                return Ok(out);
            }
            if c == b'\n' {
                return Err(format!("front/js-parse line {}:{}: E_JS_LEX: unterminated string", l, c0));
            }
            if c == b'\\' {
                self.bump();
                let e = self.bump();
                match e {
                    b'n' => out.push('\n'),
                    b't' => out.push('\t'),
                    b'r' => out.push('\r'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000c}'),
                    b'v' => out.push('\u{000b}'),
                    b'0' => out.push('\0'),
                    b'\n' => {}
                    b'x' => {
                        for _ in 0..2 {
                            if self.peek().is_ascii_hexdigit() {
                                self.bump();
                            }
                        }
                    }
                    b'u' => {
                        if self.peek() == b'{' {
                            self.bump();
                            while self.pos < self.src.len() && self.peek() != b'}' {
                                self.bump();
                            }
                            if self.peek() == b'}' {
                                self.bump();
                            }
                        } else {
                            for _ in 0..4 {
                                if self.peek().is_ascii_hexdigit() {
                                    self.bump();
                                }
                            }
                        }
                    }
                    other => {
                        if other >= 0x80 {
                            self.pos -= 1;
                            self.col -= 1;
                            self.bump_char(&mut out);
                        } else {
                            out.push(other as char);
                        }
                    }
                }
            } else {
                self.bump_char(&mut out);
            }
        }
        Err(format!("front/js-parse line {}:{}: E_JS_LEX: unterminated string", l, c0))
    }
    fn lex_template(&mut self) -> Result<String, String> {
        let (l, c0) = (self.line, self.col);
        self.bump(); // opening backtick
        let mut raw = String::new();
        while self.pos < self.src.len() {
            let c = self.peek();
            if c == b'\\' {
                self.bump();
                if self.pos < self.src.len() {
                    let e = self.bump();
                    raw.push('\\');
                    raw.push(e as char);
                }
                continue;
            }
            if c == b'$' && self.peek_at(1) == b'{' {
                return Err(format!(
                    "front/js-parse line {}:{}: E_JS_TEMPLATE_SUBST: unsupported JavaScript construct: template substitution ${{...}} (slice A12.1)",
                    self.line, self.col
                ));
            }
            if c == b'`' {
                self.bump();
                return Ok(raw);
            }
            self.bump_char(&mut raw);
        }
        Err(format!("front/js-parse line {}:{}: E_JS_LEX: unterminated template literal", l, c0))
    }
    fn lex_regex(&mut self) -> Result<(String, String), String> {
        let (l, c0) = (self.line, self.col);
        self.bump(); // opening slash
        let mut pat = String::new();
        let mut in_class = false;
        while self.pos < self.src.len() {
            let c = self.peek();
            if c == b'\n' || c == b'\r' {
                return Err(format!("front/js-parse line {}:{}: E_JS_LEX: unterminated regex literal", l, c0));
            }
            if c == b'\\' {
                self.bump();
                pat.push('\\');
                if self.pos < self.src.len() {
                    self.bump_char(&mut pat);
                }
                continue;
            }
            if c == b'[' {
                in_class = true;
                self.bump();
                pat.push('[');
                continue;
            }
            if c == b']' && in_class {
                in_class = false;
                self.bump();
                pat.push(']');
                continue;
            }
            if c == b'/' && !in_class {
                self.bump();
                let mut flags = String::new();
                while self.pos < self.src.len() && self.peek().is_ascii_alphabetic() {
                    self.bump_char(&mut flags);
                }
                return Ok((pat, flags));
            }
            self.bump_char(&mut pat);
        }
        Err(format!("front/js-parse line {}:{}: E_JS_LEX: unterminated regex literal", l, c0))
    }
    fn lex_number(&mut self) -> JTok {
        let start = self.pos;
        let mut is_float = false;
        if self.peek() == b'0' && (self.peek_at(1) == b'x' || self.peek_at(1) == b'X'
            || self.peek_at(1) == b'b' || self.peek_at(1) == b'B'
            || self.peek_at(1) == b'o' || self.peek_at(1) == b'O')
        {
            self.bump();
            self.bump();
            while self.pos < self.src.len()
                && (self.peek().is_ascii_hexdigit() || self.peek() == b'_')
            {
                self.bump();
            }
        } else {
            if self.peek() == b'.' {
                is_float = true;
                self.bump();
            }
            while self.pos < self.src.len() && (self.peek().is_ascii_digit() || self.peek() == b'_') {
                self.bump();
            }
            if self.peek() == b'.' {
                is_float = true;
                self.bump();
                while self.pos < self.src.len() && (self.peek().is_ascii_digit() || self.peek() == b'_') {
                    self.bump();
                }
            }
            if self.peek() == b'e' || self.peek() == b'E' {
                let save = self.pos;
                self.bump();
                if self.peek() == b'+' || self.peek() == b'-' {
                    self.bump();
                }
                if self.peek().is_ascii_digit() {
                    is_float = true;
                    while self.pos < self.src.len() && self.peek().is_ascii_digit() {
                        self.bump();
                    }
                } else {
                    self.pos = save;
                }
            }
        }
        let s = String::from_utf8_lossy(&self.src[start..self.pos]).to_string();
        if is_float { JTok::Float(s) } else { JTok::Int(s) }
    }

    fn regex_allowed_after(tok: &JTok) -> bool {
        match tok {
            JTok::Ident(s) => matches!(
                s.as_str(),
                "return" | "typeof" | "void" | "delete" | "new" | "throw" | "case"
                    | "in" | "of" | "instanceof" | "await" | "else" | "do" | "yield"
            ),
            JTok::Int(_) | JTok::Float(_) | JTok::Str(_) | JTok::Template(_) | JTok::Regex(_, _) => false,
            JTok::Punct(p) => !matches!(*p, ")" | "]" | "++" | "--"),
            JTok::Eof => true,
        }
    }

    fn tokenize(text: &'a str) -> Result<Vec<LexTok>, String> {
        let mut lx = Lexer::new(text);
        let mut out = Vec::new();
        loop {
            lx.skip_trivia()?;
            let (line, col) = (lx.line, lx.col);
            if lx.pos >= lx.src.len() {
                out.push(LexTok { tok: JTok::Eof, line, col });
                return Ok(out);
            }
            let c = lx.peek();
            let tok = if Self::is_ident_start(c) {
                let start = lx.pos;
                while lx.pos < lx.src.len() && Self::is_ident_cont(lx.peek()) {
                    lx.bump();
                }
                JTok::Ident(std::str::from_utf8(&lx.src[start..lx.pos]).unwrap_or("").to_string())
            } else if c == b'"' || c == b'\'' {
                JTok::Str(lx.lex_string(c)?)
            } else if c == b'`' {
                JTok::Template(lx.lex_template()?)
            } else if c.is_ascii_digit() || (c == b'.' && lx.peek_at(1).is_ascii_digit()) {
                lx.lex_number()
            } else if c == b'/' && lx.regex_after {
                let (pat, flags) = lx.lex_regex()?;
                JTok::Regex(pat, flags)
            } else {
                let rest = &lx.src[lx.pos..];
                let mut matched = None;
                for p in PUNCTS {
                    if rest.starts_with(p.as_bytes()) {
                        matched = Some(*p);
                        break;
                    }
                }
                match matched {
                    Some(p) => {
                        for _ in 0..p.len() {
                            lx.bump();
                        }
                        JTok::Punct(p)
                    }
                    None => {
                        return Err(format!(
                            "front/js-parse line {}:{}: E_JS_LEX: unexpected character '{}'",
                            line, col, c as char
                        ));
                    }
                }
            };
            lx.regex_after = Self::regex_allowed_after(&tok);
            out.push(LexTok { tok, line, col });
        }
    }
}

// ============================================================================
// 2. Syntax tree (ESTree-shaped, every node is retained)
// ============================================================================

struct JsProgram {
    body: Vec<Stmt>,
}

enum Stmt {
    FunctionDecl { name: String, params: Vec<Pattern>, body: Vec<Stmt>, is_async: bool },
    VarDecl { kind: String, decls: Vec<(Pattern, Option<Expr>)> },
    Expr(Expr),
    Block(Vec<Stmt>),
    If { test: Expr, cons: Box<Stmt>, alt: Option<Box<Stmt>> },
    Return(Option<Expr>),
    While { test: Expr, body: Box<Stmt> },
    DoWhile { body: Box<Stmt>, test: Expr },
    For { init: Option<Box<Stmt>>, test: Option<Expr>, update: Option<Expr>, body: Box<Stmt> },
    ForOf { left: Box<Stmt>, right: Expr, body: Box<Stmt> },
    Try { block: Vec<Stmt>, handler: Option<CatchClause>, finalizer: Option<Vec<Stmt>> },
    Throw(Expr),
    Break(Option<String>),
    Continue(Option<String>),
    Empty,
}

struct CatchClause {
    param: Option<Pattern>,
    body: Vec<Stmt>,
}

enum Pattern {
    Ident(String),
    Array(Vec<Option<Pattern>>),
    Object(Vec<ObjPatProp>),
    Target(Box<Expr>),
}

struct ObjPatProp {
    key: PropKey,
    value: Pattern,
    shorthand: bool,
}

enum PropKey {
    Ident(String),
    Str(String),
    Num(String),
}

enum Expr {
    Ident(String),
    Lit(Lit),
    Regex(String, String),
    Template(String),
    This,
    Array(Vec<ArrayItem>),
    Object(Vec<ObjProp>),
    Function { name: Option<String>, params: Vec<Pattern>, body: Vec<Stmt>, is_async: bool },
    Arrow { params: Vec<Pattern>, body: ArrowBody, is_async: bool },
    Member { object: Box<Expr>, property: Box<Expr>, computed: bool, line: u32 },
    Call { callee: Box<Expr>, args: Vec<CallArg>, line: u32 },
    New { callee: Box<Expr>, args: Vec<CallArg>, line: u32 },
    Unary { op: String, arg: Box<Expr> },
    Update { op: String, prefix: bool, arg: Box<Expr> },
    Binary { op: String, left: Box<Expr>, right: Box<Expr> },
    Logical { op: String, left: Box<Expr>, right: Box<Expr> },
    Assign { op: String, left: AssignLeft, right: Box<Expr>, line: u32 },
    Cond { test: Box<Expr>, cons: Box<Expr>, alt: Box<Expr> },
    Await(Box<Expr>),
}

enum Lit {
    Num(String),
    Str(String),
    Bool(bool),
    Null,
}

enum ArrowBody {
    Block(Vec<Stmt>),
    Expr(Box<Expr>),
}

enum ArrayItem {
    Hole,
    Item(Expr),
    Spread(Expr),
}

enum CallArg {
    Item(Expr),
    Spread(Expr),
}

struct ObjProp {
    key: PropKey,
    value: Option<Expr>,
    shorthand: bool,
    method: bool,
}

enum AssignLeft {
    Expr(Box<Expr>),
    Pattern(Pattern),
}

// ============================================================================
// 3. Parser + exact node counts
// ============================================================================

struct Parser {
    toks: Vec<LexTok>,
    pos: usize,
    counts: BTreeMap<&'static str, u64>,
    regex_literals: u64,
    top_functions: u32,
    top_statements: u32,
    skipped: u32,
    sabotage: Option<String>,
}

#[derive(Debug)]
pub struct ParseReport {
    pub path: String,
    pub top_items: usize,
    pub top_functions: usize,
    pub top_statements: usize,
    pub skipped: u32,
    pub regex_literals: u64,
    pub counts: BTreeMap<&'static str, u64>,
    pub sabotage: Option<String>,
}

impl Parser {
    fn new(toks: Vec<LexTok>) -> Parser {
        Parser {
            toks,
            pos: 0,
            counts: BTreeMap::new(),
            regex_literals: 0,
            top_functions: 0,
            top_statements: 0,
            skipped: 0,
            sabotage: None,
        }
    }
    fn cnt(&mut self, kind: &'static str) {
        *self.counts.entry(kind).or_insert(0) += 1;
    }
    fn cur(&self) -> &JTok {
        &self.toks.get(self.pos).map(|t| &t.tok).unwrap_or(&JTok::Eof)
    }
    fn peek(&self, n: usize) -> &JTok {
        self.toks.get(self.pos + n).map(|t| &t.tok).unwrap_or(&JTok::Eof)
    }
    fn cur_line(&self) -> u32 {
        self.toks.get(self.pos).map(|t| t.line).unwrap_or(0)
    }
    fn cur_col(&self) -> u32 {
        self.toks.get(self.pos).map(|t| t.col).unwrap_or(0)
    }
    fn prev_line(&self) -> u32 {
        if self.pos == 0 { 0 } else { self.toks.get(self.pos - 1).map(|t| t.line).unwrap_or(0) }
    }
    fn line(&self) -> u32 { self.cur_line() }
    fn bump(&mut self) -> JTok {
        let t = self.cur().clone();
        if self.pos + 1 < self.toks.len() {
            self.pos += 1;
        } else if self.pos < self.toks.len() {
            self.pos = self.toks.len();
        }
        t
    }
    fn is_ident(&self, s: &str) -> bool {
        matches!(self.cur(), JTok::Ident(x) if x == s)
    }
    fn is_punct(&self, s: &str) -> bool {
        matches!(self.cur(), JTok::Punct(p) if *p == s)
    }
    fn eat_ident(&mut self, s: &str) -> bool {
        if self.is_ident(s) { self.bump(); true } else { false }
    }
    fn eat_punct(&mut self, s: &str) -> bool {
        if self.is_punct(s) { self.bump(); true } else { false }
    }
    fn expect_ident(&mut self, what: &str) -> Result<String, String> {
        let line = self.cur_line();
        let col = self.cur_col();
        match self.bump() {
            JTok::Ident(s) => Ok(s),
            other => Err(format!(
                "front/js-parse line {}:{}: E_JS_SYNTAX: expected {} but found {:?}",
                line, col, what, other
            )),
        }
    }
    fn expect_punct(&mut self, s: &str) -> Result<(), String> {
        if self.eat_punct(s) {
            Ok(())
        } else {
            let line = self.cur_line();
            let col = self.cur_col();
            Err(format!(
                "front/js-parse line {}:{}: E_JS_SYNTAX: expected '{}' but found {:?}",
                line, col, s, self.cur()
            ))
        }
    }
    fn terr(&self, code: &str, msg: &str) -> String {
        format!("front/js-parse line {}:{}: E_JS_{}: {}", self.line(), self.cur_col(), code, msg)
    }
    fn semi(&mut self, what: &str) -> Result<(), String> {
        if self.eat_punct(";") {
            return Ok(());
        }
        if matches!(self.cur(), JTok::Eof) || self.is_punct("}") {
            return Ok(());
        }
        if self.cur_line() > self.prev_line() {
            return Ok(());
        }
        Err(self.terr("SYNTAX", &format!("expected ';' after {} but found {:?}", what, self.cur())))
    }

    // ---------------------------------------------------------------- program
    fn parse_program(&mut self) -> Result<JsProgram, String> {
        self.cnt("Program");
        let mut body = Vec::new();
        let mut item_diffs: Vec<(bool, BTreeMap<&'static str, u64>)> = Vec::new();
        while !matches!(self.cur(), JTok::Eof) {
            let before = self.counts.clone();
            let st = self.parse_stmt()?;
            let mut diff = BTreeMap::new();
            for (k, v) in &self.counts {
                let b = *before.get(k).unwrap_or(&0);
                if *v > b {
                    diff.insert(*k, *v - b);
                }
            }
            let is_fn = matches!(&st, Stmt::FunctionDecl { .. });
            if is_fn {
                self.top_functions += 1;
            } else {
                self.top_statements += 1;
            }
            item_diffs.push((is_fn, diff));
            body.push(st);
        }
        let mut sabotage = None;
        if std::env::var("LILA_A12_SABOTAGE").is_ok() && !body.is_empty() {
            let idx = body.len();
            body.pop();
            let (was_fn, diff) = item_diffs.pop().unwrap();
            for (k, v) in diff {
                if let Some(e) = self.counts.get_mut(k) {
                    *e = e.saturating_sub(v);
                    if *e == 0 {
                        self.counts.remove(k);
                    }
                }
            }
            if was_fn {
                self.top_functions -= 1;
            } else {
                self.top_statements -= 1;
            }
            sabotage = Some(format!(
                "dropped last top-level {} (item #{}); counted as a skip",
                if was_fn { "function" } else { "statement" },
                idx
            ));
            self.skipped += 1;
            self.sabotage = sabotage.clone();
        }
        Ok(JsProgram { body })
    }

    // ---------------------------------------------------------------- statements
    fn parse_block(&mut self) -> Result<Vec<Stmt>, String> {
        self.cnt("BlockStatement");
        self.expect_punct("{")?;
        let mut out = Vec::new();
        while !self.is_punct("}") {
            if matches!(self.cur(), JTok::Eof) {
                return Err(self.terr("SYNTAX", "unterminated block"));
            }
            out.push(self.parse_stmt()?);
        }
        self.expect_punct("}")?;
        Ok(out)
    }

    fn parse_function_decl(&mut self, is_async: bool) -> Result<Stmt, String> {
        self.expect_ident("function")?;
        self.cnt("FunctionDeclaration");
        let name = self.expect_ident("function name")?;
        self.cnt("Identifier");
        let params = self.parse_params()?;
        let body = self.parse_block()?;
        Ok(Stmt::FunctionDecl { name, params, body, is_async })
    }

    fn parse_var_decl_core(&mut self, kind: String) -> Result<Stmt, String> {
        self.cnt("VariableDeclaration");
        let mut decls = Vec::new();
        loop {
            if self.is_punct("{") || self.is_punct("[") {
                // pattern declarator
            }
            let pat = self.parse_pattern()?;
            let init = if self.eat_punct("=") {
                Some(self.parse_assign()?)
            } else {
                None
            };
            self.cnt("VariableDeclarator");
            decls.push((pat, init));
            if !self.eat_punct(",") {
                break;
            }
        }
        Ok(Stmt::VarDecl { kind, decls })
    }

    fn parse_var_decl_stmt(&mut self) -> Result<Stmt, String> {
        let kind = match self.bump() {
            JTok::Ident(s) => s,
            _ => unreachable!(),
        };
        let st = self.parse_var_decl_core(kind)?;
        self.semi("variable declaration")?;
        Ok(st)
    }

    fn parse_stmt(&mut self) -> Result<Stmt, String> {
        if self.eat_punct(";") {
            self.cnt("EmptyStatement");
            return Ok(Stmt::Empty);
        }
        if self.is_punct("{") {
            let b = self.parse_block()?;
            return Ok(Stmt::Block(b));
        }
        if self.is_ident("function") {
            return self.parse_function_decl(false);
        }
        if self.is_ident("async") && matches!(self.peek(1), JTok::Ident(s) if s == "function") {
            self.bump();
            return self.parse_function_decl(true);
        }
        if self.is_ident("let") || self.is_ident("const") || self.is_ident("var") {
            return self.parse_var_decl_stmt();
        }
        if self.is_ident("if") {
            self.bump();
            self.cnt("IfStatement");
            self.expect_punct("(")?;
            let test = self.parse_assign()?;
            self.expect_punct(")")?;
            let cons = Box::new(self.parse_stmt()?);
            let alt = if self.eat_ident("else") {
                Some(Box::new(self.parse_stmt()?))
            } else {
                None
            };
            return Ok(Stmt::If { test, cons, alt });
        }
        if self.is_ident("for") {
            return self.parse_for();
        }
        if self.is_ident("while") {
            self.bump();
            self.cnt("WhileStatement");
            self.expect_punct("(")?;
            let test = self.parse_assign()?;
            self.expect_punct(")")?;
            let body = Box::new(self.parse_stmt()?);
            return Ok(Stmt::While { test, body });
        }
        if self.is_ident("do") {
            self.bump();
            self.cnt("DoWhileStatement");
            let body = Box::new(self.parse_stmt()?);
            if !self.eat_ident("while") {
                return Err(self.terr("SYNTAX", "expected 'while' after do body"));
            }
            self.expect_punct("(")?;
            let test = self.parse_assign()?;
            self.expect_punct(")")?;
            self.semi("do..while")?;
            return Ok(Stmt::DoWhile { body, test });
        }
        if self.is_ident("try") {
            self.bump();
            self.cnt("TryStatement");
            let block = self.parse_block()?;
            let handler = if self.eat_ident("catch") {
                self.cnt("CatchClause");
                let param = if self.eat_punct("(") {
                    let p = self.parse_pattern()?;
                    self.expect_punct(")")?;
                    Some(p)
                } else {
                    None
                };
                let body = self.parse_block()?;
                Some(CatchClause { param, body })
            } else {
                None
            };
            let finalizer = if self.eat_ident("finally") {
                Some(self.parse_block()?)
            } else {
                None
            };
            if handler.is_none() && finalizer.is_none() {
                return Err(self.terr("SYNTAX", "try without catch or finally"));
            }
            return Ok(Stmt::Try { block, handler, finalizer });
        }
        if self.is_ident("throw") {
            self.bump();
            self.cnt("ThrowStatement");
            let e = self.parse_assign()?;
            self.semi("throw statement")?;
            return Ok(Stmt::Throw(e));
        }
        if self.is_ident("return") {
            self.bump();
            self.cnt("ReturnStatement");
            let val = if self.is_punct(";") || self.is_punct("}") || matches!(self.cur(), JTok::Eof) {
                None
            } else {
                Some(self.parse_assign()?)
            };
            self.semi("return statement")?;
            return Ok(Stmt::Return(val));
        }
        if self.is_ident("break") || self.is_ident("continue") {
            let is_break = self.is_ident("break");
            self.bump();
            self.cnt(if is_break { "BreakStatement" } else { "ContinueStatement" });
            let label = if matches!(self.cur(), JTok::Ident(_)) {
                let s = self.expect_ident("label")?;
                self.cnt("Identifier");
                Some(s)
            } else {
                None
            };
            self.semi("break/continue")?;
            return Ok(if is_break { Stmt::Break(label) } else { Stmt::Continue(label) });
        }
        if self.is_ident("switch") {
            return Err(self.terr("SWITCH", "unsupported JavaScript construct: switch statement"));
        }
        if self.is_ident("class") {
            return Err(self.terr("CLASS", "unsupported JavaScript construct: class declaration"));
        }
        if self.is_ident("import") || self.is_ident("export") {
            return Err(self.terr("MODULE", "unsupported JavaScript construct: import/export"));
        }
        if self.is_ident("with") || self.is_ident("debugger") {
            return Err(self.terr("SYNTAX", "unsupported JavaScript construct: with/debugger"));
        }
        if matches!(self.cur(), JTok::Ident(_)) && matches!(self.peek(1), JTok::Punct(":")) {
            return Err(self.terr("LABELED", "unsupported JavaScript construct: labeled statement"));
        }
        let e = self.parse_expr()?;
        self.semi("expression statement")?;
        self.cnt("ExpressionStatement");
        Ok(Stmt::Expr(e))
    }

    fn for_head_kind(&self) -> Option<&'static str> {
        // Called with current token on let/const/var. Scan to depth-0 `of`, `in` or `;`.
        let mut i = self.pos + 1;
        let mut depth = 0i32;
        while i < self.toks.len() {
            match &self.toks[i].tok {
                JTok::Punct("(") | JTok::Punct("[") | JTok::Punct("{") => depth += 1,
                JTok::Punct(")") | JTok::Punct("]") | JTok::Punct("}") => {
                    if depth == 0 {
                        break;
                    }
                    depth -= 1;
                }
                JTok::Punct(";") if depth == 0 => return None,
                JTok::Ident(s) if depth == 0 && s == "of" => return Some("of"),
                JTok::Ident(s) if depth == 0 && s == "in" => return Some("in"),
                JTok::Eof => break,
                _ => {}
            }
            i += 1;
        }
        None
    }

    fn parse_for(&mut self) -> Result<Stmt, String> {
        self.expect_ident("for")?;
        self.expect_punct("(")?;
        if self.is_ident("let") || self.is_ident("const") || self.is_ident("var") {
            if let Some(head) = self.for_head_kind() {
                if head == "in" {
                    return Err(self.terr("FOR_IN", "unsupported JavaScript construct: for..in loop"));
                }
                let kind = match self.bump() {
                    JTok::Ident(s) => s,
                    _ => unreachable!(),
                };
                self.cnt("VariableDeclaration");
                let pat = self.parse_pattern()?;
                self.cnt("VariableDeclarator");
                if !self.eat_ident("of") {
                    return Err(self.terr("SYNTAX", "expected 'of' in for..of loop"));
                }
                let left = Box::new(Stmt::VarDecl { kind, decls: vec![(pat, None)] });
                let right = self.parse_assign()?;
                self.expect_punct(")")?;
                let body = Box::new(self.parse_stmt()?);
                self.cnt("ForOfStatement");
                return Ok(Stmt::ForOf { left, right, body });
            }
        }
        let init = if self.is_punct(";") {
            self.bump();
            None
        } else if self.is_ident("let") || self.is_ident("const") || self.is_ident("var") {
            let kind = match self.bump() {
                JTok::Ident(s) => s,
                _ => unreachable!(),
            };
            let st = self.parse_var_decl_core(kind)?;
            self.expect_punct(";")?;
            Some(Box::new(st))
        } else {
            let e = self.parse_assign()?;
            self.expect_punct(";")?;
            Some(Box::new(Stmt::Expr(e)))
        };
        let test = if self.is_punct(";") { None } else { Some(self.parse_assign()?) };
        self.expect_punct(";")?;
        let update = if self.is_punct(")") { None } else { Some(self.parse_assign()?) };
        self.expect_punct(")")?;
        let body = Box::new(self.parse_stmt()?);
        self.cnt("ForStatement");
        Ok(Stmt::For { init, test, update, body })
    }

    // ---------------------------------------------------------------- patterns
    fn parse_pattern(&mut self) -> Result<Pattern, String> {
        if matches!(self.cur(), JTok::Ident(_)) {
            if matches!(self.peek(1), JTok::Punct(".") | JTok::Punct("[")) {
                let e = self.parse_postfix()?;
                return Ok(Pattern::Target(Box::new(e)));
            }
            let name = self.expect_ident("binding name")?;
            self.cnt("Identifier");
            Ok(Pattern::Ident(name))
        } else if self.is_punct("[") {
            self.bump();
            self.cnt("ArrayPattern");
            let mut elems = Vec::new();
            while !self.is_punct("]") {
                if matches!(self.cur(), JTok::Eof) {
                    return Err(self.terr("SYNTAX", "unterminated array pattern"));
                }
                if self.is_punct(",") {
                    self.bump();
                    elems.push(None);
                    continue;
                }
                if self.is_punct("...") {
                    return Err(self.terr("REST_PATTERN", "unsupported JavaScript construct: rest element in pattern"));
                }
                elems.push(Some(self.parse_pattern()?));
                if !self.eat_punct(",") {
                    break;
                }
            }
            self.expect_punct("]")?;
            Ok(Pattern::Array(elems))
        } else if self.is_punct("{") {
            self.bump();
            self.cnt("ObjectPattern");
            let mut props = Vec::new();
            while !self.is_punct("}") {
                if matches!(self.cur(), JTok::Eof) {
                    return Err(self.terr("SYNTAX", "unterminated object pattern"));
                }
                if self.is_punct("...") {
                    return Err(self.terr("REST_PATTERN", "unsupported JavaScript construct: rest element in object pattern"));
                }
                let key = self.parse_prop_key()?;
                self.cnt("Property");
                let (value, shorthand) = if self.eat_punct(":") {
                    (self.parse_pattern()?, false)
                } else {
                    let name = match &key {
                        PropKey::Ident(s) => s.clone(),
                        _ => return Err(self.terr("SYNTAX", "shorthand pattern property needs an identifier key")),
                    };
                    self.cnt("Identifier");
                    (Pattern::Ident(name), true)
                };
                props.push(ObjPatProp { key, value, shorthand });
                if !self.eat_punct(",") {
                    break;
                }
            }
            self.expect_punct("}")?;
            Ok(Pattern::Object(props))
        } else {
            Err(self.terr("PATTERN", "expected a binding pattern"))
        }
    }

    fn parse_prop_key(&mut self) -> Result<PropKey, String> {
        let line = self.cur_line();
        let col = self.cur_col();
        match self.bump() {
            JTok::Ident(s) => {
                self.cnt("Identifier");
                Ok(PropKey::Ident(s))
            }
            JTok::Str(s) => {
                self.cnt("Literal");
                Ok(PropKey::Str(s))
            }
            JTok::Int(s) | JTok::Float(s) => {
                self.cnt("Literal");
                Ok(PropKey::Num(s))
            }
            JTok::Punct("[") => Err(format!(
                "front/js-parse line {}:{}: E_JS_COMPUTED_KEY: unsupported JavaScript construct: computed property key",
                line, col
            )),
            other => Err(format!(
                "front/js-parse line {}:{}: E_JS_SYNTAX: expected property key but found {:?}",
                line, col, other
            )),
        }
    }

    fn parse_params(&mut self) -> Result<Vec<Pattern>, String> {
        self.expect_punct("(")?;
        let mut out = Vec::new();
        while !self.is_punct(")") {
            if matches!(self.cur(), JTok::Eof) {
                return Err(self.terr("SYNTAX", "unterminated parameter list"));
            }
            if self.is_punct("...") {
                return Err(self.terr("REST_PARAM", "unsupported JavaScript construct: rest parameter"));
            }
            let pat = self.parse_pattern()?;
            if self.is_punct("=") {
                return Err(self.terr("DEFAULT_PARAM", "unsupported JavaScript construct: default parameter"));
            }
            out.push(pat);
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct(")")?;
        Ok(out)
    }

    // ---------------------------------------------------------------- expressions
    fn arrow_after_lparen(&self, start: usize) -> bool {
        let mut i = start;
        let mut depth = 0i32;
        while i < self.toks.len() {
            match &self.toks[i].tok {
                JTok::Punct("(") => depth += 1,
                JTok::Punct(")") => {
                    depth -= 1;
                    if depth == 0 {
                        return matches!(self.toks.get(i + 1).map(|t| &t.tok), Some(JTok::Punct("=>")));
                    }
                }
                JTok::Eof => return false,
                _ => {}
            }
            i += 1;
        }
        false
    }

    fn parse_expr(&mut self) -> Result<Expr, String> {
        self.parse_assign()
    }

    fn parse_assign(&mut self) -> Result<Expr, String> {
        let assign_line = self.cur_line();
        // async arrows
        if self.is_ident("async") {
            if matches!(self.peek(1), JTok::Ident(_)) && matches!(self.peek(2), JTok::Punct("=>")) {
                self.bump();
                let name = self.expect_ident("arrow parameter")?;
                self.cnt("Identifier");
                return self.finish_arrow(vec![Pattern::Ident(name)], true);
            }
            if matches!(self.peek(1), JTok::Punct("(")) && self.arrow_after_lparen(self.pos + 1) {
                self.bump();
                let params = self.parse_params()?;
                return self.finish_arrow(params, true);
            }
        }
        // single-identifier arrow
        if matches!(self.cur(), JTok::Ident(_)) && matches!(self.peek(1), JTok::Punct("=>")) {
            let name = self.expect_ident("arrow parameter")?;
            self.cnt("Identifier");
            return self.finish_arrow(vec![Pattern::Ident(name)], false);
        }
        // parenthesized arrow
        if self.is_punct("(") && self.arrow_after_lparen(self.pos) {
            let params = self.parse_params()?;
            return self.finish_arrow(params, false);
        }
        // destructuring assignment: [a, b] = ... or ({a} = ...) (brace form is uncommon)
        if (self.is_punct("[") || self.is_punct("{")) && self.pattern_assign_ahead() {
            let pat = self.parse_pattern()?;
            self.expect_punct("=")?;
            let rhs = self.parse_assign()?;
            self.cnt("AssignmentExpression");
            return Ok(Expr::Assign {
                op: "=".into(),
                left: AssignLeft::Pattern(pat),
                right: Box::new(rhs),
                line: assign_line,
            });
        }
        let lhs = self.parse_cond()?;
        if let Some(op) = self.peek_assign_op() {
            self.bump();
            let rhs = self.parse_assign()?;
            self.cnt("AssignmentExpression");
            return Ok(Expr::Assign {
                op,
                left: AssignLeft::Expr(Box::new(lhs)),
                right: Box::new(rhs),
                line: assign_line,
            });
        }
        Ok(lhs)
    }

    fn finish_arrow(&mut self, params: Vec<Pattern>, is_async: bool) -> Result<Expr, String> {
        self.expect_punct("=>")?;
        self.cnt("ArrowFunctionExpression");
        let body = if self.is_punct("{") {
            ArrowBody::Block(self.parse_block()?)
        } else {
            ArrowBody::Expr(Box::new(self.parse_assign()?))
        };
        Ok(Expr::Arrow { params, body, is_async })
    }

    fn pattern_assign_ahead(&self) -> bool {
        let mut i = self.pos;
        let mut depth = 0i32;
        while i < self.toks.len() {
            match &self.toks[i].tok {
                JTok::Punct("(") | JTok::Punct("[") | JTok::Punct("{") => depth += 1,
                JTok::Punct(")") | JTok::Punct("]") | JTok::Punct("}") => {
                    depth -= 1;
                    if depth == 0 {
                        return matches!(self.toks.get(i + 1).map(|t| &t.tok), Some(JTok::Punct("=")));
                    }
                }
                JTok::Eof => return false,
                _ => {}
            }
            i += 1;
        }
        false
    }

    fn peek_assign_op(&self) -> Option<String> {
        match self.cur() {
            JTok::Punct(p) if matches!(*p, "=" | "+=" | "-=" | "*=" | "/=" | "%=" | "&=" | "|=" | "^=" | "<<=" | ">>=" | ">>>=" | "**=") => {
                Some((*p).to_string())
            }
            JTok::Punct("&&=") | JTok::Punct("||=") | JTok::Punct("??=") => None,
            _ => None,
        }
    }

    fn parse_cond(&mut self) -> Result<Expr, String> {
        let test = self.parse_bin(0)?;
        if self.eat_punct("?") {
            let cons = self.parse_assign()?;
            self.expect_punct(":")?;
            let alt = self.parse_assign()?;
            self.cnt("ConditionalExpression");
            return Ok(Expr::Cond { test: Box::new(test), cons: Box::new(cons), alt: Box::new(alt) });
        }
        Ok(test)
    }

    fn parse_bin(&mut self, min_prec: u8) -> Result<Expr, String> {
        let mut lhs = self.parse_unary()?;
        loop {
            let (op, prec, is_logical) = match self.cur() {
                JTok::Punct("||") => ("||".to_string(), 1, true),
                JTok::Punct("&&") => ("&&".to_string(), 2, true),
                JTok::Punct("??") => {
                    return Err(self.terr("NULLISH", "unsupported JavaScript construct: nullish coalescing"));
                }
                JTok::Punct("|") => ("|".to_string(), 3, false),
                JTok::Punct("^") => ("^".to_string(), 4, false),
                JTok::Punct("&") => ("&".to_string(), 5, false),
                JTok::Punct("==") | JTok::Punct("===") | JTok::Punct("!=") | JTok::Punct("!==") => {
                    (match self.cur() { JTok::Punct(p) => (*p).to_string(), _ => unreachable!() }, 6, false)
                }
                JTok::Punct("<") | JTok::Punct("<=") | JTok::Punct(">") | JTok::Punct(">=") => {
                    (match self.cur() { JTok::Punct(p) => (*p).to_string(), _ => unreachable!() }, 7, false)
                }
                JTok::Ident(s) if s == "in" || s == "instanceof" => (s.clone(), 7, false),
                JTok::Punct("<<") | JTok::Punct(">>") | JTok::Punct(">>>") => {
                    (match self.cur() { JTok::Punct(p) => (*p).to_string(), _ => unreachable!() }, 8, false)
                }
                JTok::Punct("+") | JTok::Punct("-") => {
                    (match self.cur() { JTok::Punct(p) => (*p).to_string(), _ => unreachable!() }, 9, false)
                }
                JTok::Punct("*") | JTok::Punct("/") | JTok::Punct("%") => {
                    (match self.cur() { JTok::Punct(p) => (*p).to_string(), _ => unreachable!() }, 10, false)
                }
                JTok::Punct("**") => ("**".to_string(), 11, false),
                JTok::Punct("?.") => {
                    return Err(self.terr("OPTIONAL_CHAIN", "unsupported JavaScript construct: optional chaining"));
                }
                _ => break,
            };
            if prec < min_prec {
                break;
            }
            self.bump();
            let rhs = if op == "**" {
                self.parse_bin(prec)?
            } else {
                self.parse_bin(prec + 1)?
            };
            lhs = if is_logical {
                self.cnt("LogicalExpression");
                Expr::Logical { op, left: Box::new(lhs), right: Box::new(rhs) }
            } else {
                self.cnt("BinaryExpression");
                Expr::Binary { op, left: Box::new(lhs), right: Box::new(rhs) }
            };
        }
        Ok(lhs)
    }

    fn parse_unary(&mut self) -> Result<Expr, String> {
        if let JTok::Punct(p) = self.cur() {
            match *p {
                "!" | "-" | "+" | "~" => {
                    let op = (*p).to_string();
                    self.bump();
                    let arg = self.parse_unary()?;
                    self.cnt("UnaryExpression");
                    return Ok(Expr::Unary { op, arg: Box::new(arg) });
                }
                "++" | "--" => {
                    let op = (*p).to_string();
                    self.bump();
                    let arg = self.parse_unary()?;
                    self.cnt("UpdateExpression");
                    return Ok(Expr::Update { op, prefix: true, arg: Box::new(arg) });
                }
                _ => {}
            }
        }
        if self.is_ident("typeof") || self.is_ident("void") || self.is_ident("delete") {
            let op = self.expect_ident("unary operator")?;
            let arg = self.parse_unary()?;
            self.cnt("UnaryExpression");
            return Ok(Expr::Unary { op, arg: Box::new(arg) });
        }
        if self.is_ident("await") {
            self.bump();
            let arg = self.parse_unary()?;
            self.cnt("AwaitExpression");
            return Ok(Expr::Await(Box::new(arg)));
        }
        self.parse_postfix()
    }

    fn parse_postfix(&mut self) -> Result<Expr, String> {
        let mut e = self.parse_primary()?;
        loop {
            if self.eat_punct(".") {
                let member_line = self.cur_line();
                let name = self.expect_ident("property name")?;
                self.cnt("Identifier");
                self.cnt("MemberExpression");
                e = Expr::Member {
                    object: Box::new(e),
                    property: Box::new(Expr::Ident(name)),
                    computed: false,
                    line: member_line,
                };
            } else if self.is_punct("?.") {
                return Err(self.terr("OPTIONAL_CHAIN", "unsupported JavaScript construct: optional chaining"));
            } else if self.eat_punct("[") {
                let member_line = self.cur_line();
                let idx = self.parse_assign()?;
                self.expect_punct("]")?;
                self.cnt("MemberExpression");
                e = Expr::Member {
                    object: Box::new(e),
                    property: Box::new(idx),
                    computed: true,
                    line: member_line,
                };
            } else if self.is_punct("(") {
                let call_line = self.cur_line();
                let args = self.parse_call_args()?;
                self.cnt("CallExpression");
                e = Expr::Call { callee: Box::new(e), args, line: call_line };
            } else if self.eat_punct("++") || self.eat_punct("--") {
                let op = match self.toks.get(self.pos.saturating_sub(1)).map(|t| &t.tok) {
                    Some(JTok::Punct(p)) => (*p).to_string(),
                    _ => "++".to_string(),
                };
                self.cnt("UpdateExpression");
                e = Expr::Update { op, prefix: false, arg: Box::new(e) };
            } else {
                break;
            }
        }
        Ok(e)
    }

    fn parse_call_args(&mut self) -> Result<Vec<CallArg>, String> {
        self.expect_punct("(")?;
        let mut args = Vec::new();
        while !self.is_punct(")") {
            if matches!(self.cur(), JTok::Eof) {
                return Err(self.terr("SYNTAX", "unterminated call"));
            }
            if self.eat_punct("...") {
                let a = self.parse_assign()?;
                self.cnt("SpreadElement");
                args.push(CallArg::Spread(a));
            } else {
                args.push(CallArg::Item(self.parse_assign()?));
            }
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct(")")?;
        Ok(args)
    }

    fn parse_new(&mut self) -> Result<Expr, String> {
        let new_line = self.prev_line();
        self.cnt("NewExpression");
        let mut callee = if matches!(self.cur(), JTok::Punct("(")) {
            return Err(self.terr("NEW_CALLEE", "unsupported JavaScript construct: parenthesized new callee"));
        } else {
            let name = self.expect_ident("constructor name")?;
            self.cnt("Identifier");
            Expr::Ident(name)
        };
        loop {
            if self.eat_punct(".") {
                let p = self.expect_ident("property name")?;
                self.cnt("Identifier");
                self.cnt("MemberExpression");
                callee = Expr::Member {
                    object: Box::new(callee),
                    property: Box::new(Expr::Ident(p)),
                    computed: false,
                    line: self.prev_line(),
                };
            } else if self.eat_punct("[") {
                let idx = self.parse_assign()?;
                self.expect_punct("]")?;
                self.cnt("MemberExpression");
                callee = Expr::Member {
                    object: Box::new(callee),
                    property: Box::new(idx),
                    computed: true,
                    line: self.prev_line(),
                };
            } else {
                break;
            }
        }
        let args = if self.is_punct("(") { self.parse_call_args()? } else { Vec::new() };
        Ok(Expr::New { callee: Box::new(callee), args, line: new_line })
    }

    fn parse_function_expr(&mut self, is_async: bool) -> Result<Expr, String> {
        self.expect_ident("function")?;
        self.cnt("FunctionExpression");
        let name = if matches!(self.cur(), JTok::Ident(_)) {
            let n = self.expect_ident("function name")?;
            self.cnt("Identifier");
            Some(n)
        } else {
            None
        };
        let params = self.parse_params()?;
        let body = self.parse_block()?;
        Ok(Expr::Function { name, params, body, is_async })
    }

    fn parse_primary(&mut self) -> Result<Expr, String> {
        let line = self.cur_line();
        let col = self.cur_col();
        match self.bump() {
            JTok::Int(s) => {
                self.cnt("Literal");
                Ok(Expr::Lit(Lit::Num(s)))
            }
            JTok::Float(s) => {
                self.cnt("Literal");
                Ok(Expr::Lit(Lit::Num(s)))
            }
            JTok::Str(s) => {
                self.cnt("Literal");
                Ok(Expr::Lit(Lit::Str(s)))
            }
            JTok::Template(s) => {
                self.cnt("TemplateLiteral");
                self.cnt("TemplateElement");
                Ok(Expr::Template(s))
            }
            JTok::Regex(pat, flags) => {
                self.cnt("Literal");
                self.regex_literals += 1;
                Ok(Expr::Regex(pat, flags))
            }
            JTok::Ident(name) => match name.as_str() {
                "true" => {
                    self.cnt("Literal");
                    Ok(Expr::Lit(Lit::Bool(true)))
                }
                "false" => {
                    self.cnt("Literal");
                    Ok(Expr::Lit(Lit::Bool(false)))
                }
                "null" => {
                    self.cnt("Literal");
                    Ok(Expr::Lit(Lit::Null))
                }
                "this" => {
                    self.cnt("ThisExpression");
                    Ok(Expr::This)
                }
                "function" => {
                    // put the token back so parse_function_expr can consume it
                    self.pos -= 1;
                    self.parse_function_expr(false)
                }
                "new" => self.parse_new(),
                "class" => Err(format!(
                    "front/js-parse line {}:{}: E_JS_CLASS: unsupported JavaScript construct: class expression",
                    line, col
                )),
                "async" if matches!(self.cur(), JTok::Ident(s) if s == "function") => {
                    self.parse_function_expr(true)
                }
                _ => {
                    self.cnt("Identifier");
                    Ok(Expr::Ident(name))
                }
            },
            JTok::Punct("(") => {
                let e = self.parse_assign()?;
                self.expect_punct(")")?;
                Ok(e)
            }
            JTok::Punct("[") => {
                self.cnt("ArrayExpression");
                let mut elems = Vec::new();
                while !self.is_punct("]") {
                    if matches!(self.cur(), JTok::Eof) {
                        return Err(self.terr("SYNTAX", "unterminated array literal"));
                    }
                    if self.is_punct(",") {
                        self.bump();
                        elems.push(ArrayItem::Hole);
                        continue;
                    }
                    if self.eat_punct("...") {
                        let e = self.parse_assign()?;
                        self.cnt("SpreadElement");
                        elems.push(ArrayItem::Spread(e));
                    } else {
                        elems.push(ArrayItem::Item(self.parse_assign()?));
                    }
                    if !self.eat_punct(",") {
                        break;
                    }
                }
                self.expect_punct("]")?;
                Ok(Expr::Array(elems))
            }
            JTok::Punct("{") => self.parse_object_literal(),
            other => Err(format!(
                "front/js-parse line {}:{}: E_JS_SYNTAX: unexpected token {:?} in expression",
                line, col, other
            )),
        }
    }

    fn parse_object_literal(&mut self) -> Result<Expr, String> {
        self.cnt("ObjectExpression");
        let mut props = Vec::new();
        while !self.is_punct("}") {
            if matches!(self.cur(), JTok::Eof) {
                return Err(self.terr("SYNTAX", "unterminated object literal"));
            }
            if self.is_punct("...") {
                return Err(self.terr("OBJECT_SPREAD", "unsupported JavaScript construct: object spread"));
            }
            if (self.is_ident("get") || self.is_ident("set"))
                && matches!(self.peek(1), JTok::Ident(_))
                && matches!(self.peek(2), JTok::Punct("("))
            {
                return Err(self.terr("ACCESSOR", "unsupported JavaScript construct: getter/setter"));
            }
            if self.is_ident("async") && matches!(self.peek(1), JTok::Ident(_)) {
                return Err(self.terr("ASYNC_METHOD", "unsupported JavaScript construct: async method"));
            }
            let key = self.parse_prop_key()?;
            self.cnt("Property");
            if self.is_punct("(") {
                let params = self.parse_params()?;
                let body = self.parse_block()?;
                self.cnt("FunctionExpression");
                let value = Expr::Function { name: None, params, body, is_async: false };
                props.push(ObjProp { key, value: Some(value), shorthand: false, method: true });
            } else if self.eat_punct(":") {
                let value = self.parse_assign()?;
                props.push(ObjProp { key, value: Some(value), shorthand: false, method: false });
            } else {
                let name = match &key {
                    PropKey::Ident(s) => s.clone(),
                    _ => return Err(self.terr("SYNTAX", "shorthand property needs an identifier key")),
                };
                self.cnt("Identifier");
                props.push(ObjProp {
                    key,
                    value: Some(Expr::Ident(name)),
                    shorthand: true,
                    method: false,
                });
            }
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct("}")?;
        Ok(Expr::Object(props))
    }
}

pub fn parse_program_report(path: &str, text: &str) -> Result<ParseReport, String> {
    let toks = Lexer::tokenize(text)?;
    let mut p = Parser::new(toks);
    let prog = p.parse_program()?;
    Ok(ParseReport {
        path: path.to_string(),
        top_items: prog.body.len(),
        top_functions: p.top_functions as usize,
        top_statements: p.top_statements as usize,
        skipped: p.skipped,
        regex_literals: p.regex_literals,
        counts: p.counts,
        sabotage: p.sabotage,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_core_constructs_and_counts_nodes() {
        let src = "async function f(a, b) { try { const [x, y] = [a, b]; for (const q of [x, y]) { if (q) return q; } } catch (e) { throw new Error('x'); } }\nconst o = { k: 1, m(v) { return v; }, s };";
        let rep = parse_program_report("t.js", src).expect("parse");
        assert_eq!(rep.top_items, 2);
        assert_eq!(rep.top_functions, 1);
        assert_eq!(rep.top_statements, 1);
        assert_eq!(rep.skipped, 0);
        assert_eq!(rep.counts.get("FunctionDeclaration"), Some(&1));
        assert_eq!(rep.counts.get("FunctionExpression"), Some(&1));
        assert_eq!(rep.counts.get("TryStatement"), Some(&1));
        assert_eq!(rep.counts.get("CatchClause"), Some(&1));
        assert_eq!(rep.counts.get("ForOfStatement"), Some(&1));
        assert_eq!(rep.counts.get("Property"), Some(&3)); // k, method m, shorthand s
    }

    #[test]
    fn unsupported_constructs_are_named_rejections() {
        let e = parse_program_report("t.js", "class A {}").expect_err("reject");
        assert!(e.contains("E_JS_CLASS"), "{}", e);
        let e = parse_program_report("t.js", "switch (x) { default: break; }").expect_err("reject");
        assert!(e.contains("E_JS_SWITCH"), "{}", e);
        let e = parse_program_report("t.js", "const x = a?.b;").expect_err("reject");
        assert!(e.contains("E_JS_OPTIONAL_CHAIN"), "{}", e);
        let e = parse_program_report("t.js", "const x = `a${b}`;").expect_err("reject");
        assert!(e.contains("E_JS_TEMPLATE_SUBST"), "{}", e);
    }
}
