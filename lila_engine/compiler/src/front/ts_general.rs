//! Slice 3: general TypeScript/JavaScript lowering to verified LILA-SSA.
//!
//! Mechanical source-to-source front end: parses a general TS subset
//! (classes/inheritance, closures, typed arrays, structured control flow)
//! into a small typed AST, then emits ordinary LILA whose globals carry a
//! bounds-checked JS heap and an SSA register bank. The emitted LILA goes
//! through the production lexer/parser/checker and is lowered by
//! `lila_ssa::lower_program`, verified, and compiled by `codegen::gen_ssa`
//! (which consumes the verified Module directly).

use crate::front::host_lex::{HostLexer, Tok};
use std::collections::{HashMap, HashSet};

// ============================================================================
// 1. AST
// ============================================================================

#[derive(Clone, Debug)]
pub struct TsProgram {
    classes: Vec<ClassDecl>,
    funcs: Vec<FuncDecl>,
    globals: Vec<GlobalDecl>,
    init_stmts: Vec<Stmt>,
}

#[derive(Clone, Debug)]
struct GlobalDecl { name: String, ty: Option<String>, init: Option<Expr> }

#[derive(Clone, Debug)]
struct FuncDecl { name: String, params: Vec<Param>, body: Vec<Stmt> }

#[derive(Clone, Debug)]
struct Param { name: String, ty: Option<String> }

#[derive(Clone, Debug)]
struct ClassDecl {
    name: String,
    base: Option<String>,
    fields: Vec<FieldDecl>,
    ctor: Option<MethodDecl>,
    methods: Vec<MethodDecl>,
}

#[derive(Clone, Debug)]
struct FieldDecl { name: String, ty: Option<String>, default: Option<Expr> }

#[derive(Clone, Debug)]
struct MethodDecl { name: String, params: Vec<Param>, body: Vec<Stmt> }

#[derive(Clone, Debug)]
enum Expr {
    Num(f64), Bool(bool), Str(String), Template(String), Ident(String), This, Super,
    Un(UnOp, Box<Expr>), Bin(BinOp, Box<Expr>, Box<Expr>),
    Assign(AssignOp, Box<Expr>, Box<Expr>), Cond(Box<Expr>, Box<Expr>, Box<Expr>),
    Call(Box<Expr>, Vec<Expr>), Member(Box<Expr>, String), Index(Box<Expr>, Box<Expr>),
    New { class: String, args: Vec<Expr> },
    NewArray { elem: ArrKind, len: Box<Expr> },
    ArrayLit(Vec<Expr>),
    Func { id: usize, name: Option<String>, params: Vec<Param>, body: Vec<Stmt> },
    Update(IncDec, bool, Box<Expr>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ArrKind { Float32, Uint16, Uint8 }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum IncDec { Inc, Dec }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum UnOp { Neg, Not, Pos }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum BinOp {
    Add, Sub, Mul, Div, Mod,
    Lt, Le, Gt, Ge, Eq, Ne,
    LAnd, LOr, BitAnd, BitOr, BitXor, Shl, Shr,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum AssignOp { Set, Add, Sub, Mul, Div, Mod, And, Or, Xor, Shl, Shr }

#[derive(Clone, Debug)]
enum Stmt {
    Let { name: String, ty: Option<String>, init: Option<Expr> },
    Expr(Expr),
    Block(Vec<Stmt>),
    If { cond: Expr, then_s: Vec<Stmt>, else_s: Vec<Stmt> },
    While { cond: Expr, body: Vec<Stmt> },
    DoWhile { body: Vec<Stmt>, cond: Expr },
    For { init: Option<Box<Stmt>>, cond: Option<Expr>, step: Option<Expr>, body: Vec<Stmt> },
    ForOf { var: String, iter: Expr, body: Vec<Stmt> },
    ForIn { var: String, iter: Expr, body: Vec<Stmt> },
    Switch { disc: Expr, items: Vec<SwitchItem> },
    Break(Option<String>),
    Continue(Option<String>),
    Return(Option<Expr>),
    Labeled(String, Box<Stmt>),
    FuncDecl { id: usize, name: String, params: Vec<Param>, body: Vec<Stmt> },
    Empty,
}

#[derive(Clone, Debug)]
struct SwitchItem { labels: Vec<Expr>, body: Vec<Stmt> }

// ============================================================================
// 2. Parser
// ============================================================================

struct Parser {
    toks: Vec<crate::front::host_lex::LexTok>,
    pos: usize,
    next_func_id: usize,
}

impl Parser {
    fn new(toks: Vec<crate::front::host_lex::LexTok>) -> Parser {
        Parser { toks, pos: 0, next_func_id: 1 }
    }
    fn cur(&self) -> &Tok { &self.toks.get(self.pos).map(|t| &t.tok).unwrap_or(&Tok::Eof) }
    fn line(&self) -> u32 { self.toks.get(self.pos).map(|t| t.line).unwrap_or(0) }
    fn bump(&mut self) -> Tok {
        let t = self.cur().clone();
        if self.pos < self.toks.len() { self.pos += 1; }
        t
    }
    fn is_ident(&self, s: &str) -> bool { matches!(self.cur(), Tok::Ident(x) if x == s) }
    fn is_punct(&self, s: &str) -> bool { matches!(self.cur(), Tok::Punct(p) if *p == s) }
    fn eat_ident(&mut self, s: &str) -> bool { if self.is_ident(s) { self.bump(); true } else { false } }
    fn eat_punct(&mut self, s: &str) -> bool { if self.is_punct(s) { self.bump(); true } else { false } }
    fn expect_ident(&mut self, what: &str) -> Result<String, String> {
        match self.bump() {
            Tok::Ident(s) => Ok(s),
            other => Err(self.err(&format!("expected {} but found {:?}", what, other))),
        }
    }
    fn expect_punct(&mut self, s: &str) -> Result<(), String> {
        if self.eat_punct(s) { Ok(()) } else { Err(self.err(&format!("expected '{}' but found {:?}", s, self.cur()))) }
    }
    fn err(&self, msg: &str) -> String { format!("front/general-ts line {}: {}", self.line(), msg) }
    fn terr(&self, code: &str, msg: &str) -> String { format!("front/general-ts line {}: E_TS_{}: {}", self.line(), code, msg) }
    fn semi(&mut self) { self.eat_punct(";"); }

    fn parse_program(&mut self) -> Result<TsProgram, String> {
        let mut p = TsProgram { classes: Vec::new(), funcs: Vec::new(), globals: Vec::new(), init_stmts: Vec::new() };
        while !matches!(self.cur(), Tok::Eof) {
            self.skip_modifiers();
            if matches!(self.cur(), Tok::Eof) { break; }
            if self.eat_punct(";") { continue; }
            if self.is_ident("import") { self.skip_until_semi(); continue; }
            if self.is_ident("interface") || (self.is_ident("type") && self.looks_like_type_alias()) {
                self.skip_type_decl()?; continue;
            }
            if self.is_ident("class") { p.classes.push(self.parse_class()?); continue; }
            if self.is_ident("function") { p.funcs.push(self.parse_func_decl()?); continue; }
            if self.is_ident("let") || self.is_ident("const") || self.is_ident("var") {
                for st in self.parse_var_decls()? {
                    match st {
                        Stmt::Let { name, ty, init } => p.globals.push(GlobalDecl { name, ty, init }),
                        _ => return Err(self.err("bad top-level declaration")),
                    }
                }
                continue;
            }
            let s = self.parse_stmt()?;
            p.init_stmts.push(s);
        }
        Ok(p)
    }

    fn looks_like_type_alias(&self) -> bool {
        matches!(self.toks.get(self.pos + 1).map(|t| &t.tok), Some(Tok::Ident(_)))
    }
    fn skip_modifiers(&mut self) {
        loop {
            if self.is_ident("export") || self.is_ident("declare") || self.is_ident("abstract")
                || self.is_ident("public") || self.is_ident("private") || self.is_ident("protected")
                || self.is_ident("readonly") || self.is_ident("default") {
                self.bump();
            } else { break; }
        }
    }
    fn skip_until_semi(&mut self) {
        let mut depth = 0i32;
        while !matches!(self.cur(), Tok::Eof) {
            if self.is_punct("(") || self.is_punct("[") || self.is_punct("{") { depth += 1; }
            if self.is_punct(")") || self.is_punct("]") || self.is_punct("}") { depth -= 1; }
            if self.is_punct(";") && depth <= 0 { self.bump(); return; }
            self.bump();
        }
    }
    fn skip_type_decl(&mut self) -> Result<(), String> {
        self.bump();
        let mut depth = 0i32;
        while !matches!(self.cur(), Tok::Eof) {
            if self.is_punct("{") { depth += 1; self.bump(); continue; }
            if self.is_punct("}") { depth -= 1; self.bump(); if depth <= 0 { break; } continue; }
            if self.is_punct(";") && depth <= 0 { self.bump(); break; }
            self.bump();
        }
        Ok(())
    }
    fn skip_call_statement(&mut self) -> Result<(), String> {
        let mut depth = 0i32;
        while !matches!(self.cur(), Tok::Eof) {
            if self.is_punct("(") || self.is_punct("[") || self.is_punct("{") { depth += 1; self.bump(); continue; }
            if self.is_punct(")") || self.is_punct("]") || self.is_punct("}") {
                depth -= 1; self.bump();
                if depth <= 0 {
                    while self.is_punct(".") {
                        self.bump();
                        if matches!(self.cur(), Tok::Ident(_)) { self.bump(); }
                        if self.is_punct("(") { self.skip_balanced("(", ")")?; }
                    }
                    self.semi();
                    return Ok(());
                }
                continue;
            }
            if self.is_punct(";") && depth <= 0 { self.bump(); return Ok(()); }
            self.bump();
        }
        Ok(())
    }
    fn skip_balanced(&mut self, open: &str, close: &str) -> Result<(), String> {
        self.expect_punct(open)?;
        let mut depth = 1i32;
        while depth > 0 {
            if matches!(self.cur(), Tok::Eof) { return Err(self.err("unbalanced delimiters")); }
            if self.is_punct(open) { depth += 1; self.bump(); }
            else if self.is_punct(close) { depth -= 1; self.bump(); }
            else { self.bump(); }
        }
        Ok(())
    }

    fn parse_type_annotation(&mut self) -> Result<Option<String>, String> {
        self.parse_type_annotation_ex(false)
    }
    fn parse_type_annotation_ex(&mut self, arrow_stop: bool) -> Result<Option<String>, String> {
        let mut depth = 0i32;
        let mut first: Option<String> = None;
        let mut is_array = false;
        loop {
            match self.cur().clone() {
                Tok::Eof => break,
                Tok::Punct(p) if depth == 0 && matches!(p, "=" | "," | ")" | ";" | "{" | "}") => break,
                Tok::Punct("=>") if depth == 0 && !arrow_stop => { self.bump(); }
                Tok::Punct("<") => { depth += 1; self.bump(); }
                Tok::Punct(">") => { depth -= 1; self.bump(); }
                Tok::Punct("(") | Tok::Punct("[") | Tok::Punct("{") => { depth += 1; self.bump(); }
                Tok::Punct(")") | Tok::Punct("]") | Tok::Punct("}") if depth > 0 => {
                    if self.is_punct("]") && first.is_some() { is_array = true; }
                    depth -= 1; self.bump();
                }
                Tok::Ident(s) => {
                    if first.is_none() { first = Some(s); }
                    self.bump();
                }
                _ => { self.bump(); }
            }
            if depth == 0 && (self.is_punct("=") || self.is_punct(",") || self.is_punct(")") || self.is_punct(";") || self.is_punct("{") || (arrow_stop && self.is_punct("=>"))) {
                break;
            }
        }
        if let Some(mut t) = first {
            if is_array { t.push_str("[]"); }
            Ok(Some(t))
        } else { Ok(None) }
    }
    fn parse_params(&mut self) -> Result<Vec<Param>, String> {
        self.expect_punct("(")?;
        let mut out = Vec::new();
        while !self.is_punct(")") {
            if matches!(self.cur(), Tok::Eof) { return Err(self.err("unterminated parameter list")); }
            self.skip_modifiers();
            if self.is_punct(".") { return Err(self.terr("REST_PARAM", "unsupported TypeScript construct: rest parameters")); }
            if self.is_punct("{") || self.is_punct("[") { return Err(self.terr("DESTRUCTURING_PARAM", "unsupported TypeScript construct: destructuring parameters")); }
            let name = self.expect_ident("parameter name")?;
            let ty = if self.eat_punct(":") { self.parse_type_annotation()? } else { None };
            if self.is_punct("=") { return Err(self.terr("DEFAULT_PARAM", "unsupported TypeScript construct: default parameter values")); }
            out.push(Param { name, ty });
            if !self.eat_punct(",") { break; }
        }
        self.expect_punct(")")?;
        Ok(out)
    }

    fn parse_class(&mut self) -> Result<ClassDecl, String> {
        self.eat_ident("class");
        let name = self.expect_ident("class name")?;
        let base = if self.eat_ident("extends") { Some(self.expect_ident("base class name")?) } else { None };
        if self.is_ident("implements") { return Err(self.terr("IMPLEMENTS", "unsupported TypeScript construct: implements")); }
        self.expect_punct("{")?;
        let mut fields = Vec::new();
        let mut ctor = None;
        let mut methods = Vec::new();
        while !self.is_punct("}") {
            if matches!(self.cur(), Tok::Eof) { return Err(self.err("unterminated class body")); }
            if self.eat_punct(";") { continue; }
            self.skip_modifiers();
            if self.is_ident("static") { return Err(self.terr("STATIC_MEMBER", "unsupported TypeScript construct: static class members")); }
            if self.is_ident("constructor") && p_is_lparen(self.toks.get(self.pos + 1)) {
                self.bump();
                let params = self.parse_params()?;
                if self.eat_punct(":") { let _ = self.parse_type_annotation()?; }
                let body = self.parse_block()?;
                ctor = Some(MethodDecl { name: "constructor".into(), params, body });
                continue;
            }
            if (self.is_ident("get") || self.is_ident("set") || self.is_ident("async"))
                && matches!(self.toks.get(self.pos + 1).map(|t| &t.tok), Some(Tok::Ident(_))) {
                return Err(self.terr("ACCESSOR", "unsupported TypeScript construct: getters/setters/async methods"));
            }
            let mname = self.expect_ident("member name")?;
            if self.is_punct("(") {
                let params = self.parse_params()?;
                if self.eat_punct(":") { let _ = self.parse_type_annotation()?; }
                let body = self.parse_block()?;
                methods.push(MethodDecl { name: mname, params, body });
            } else {
                let ty = if self.eat_punct(":") { self.parse_type_annotation()? } else { None };
                let default = if self.eat_punct("=") { Some(self.parse_expr()?) } else { None };
                self.semi();
                fields.push(FieldDecl { name: mname, ty, default });
            }
        }
        self.expect_punct("}")?;
        Ok(ClassDecl { name, base, fields, ctor, methods })
    }

    fn parse_func_decl(&mut self) -> Result<FuncDecl, String> {
        self.eat_ident("function");
        let name = self.expect_ident("function name")?;
        let params = self.parse_params()?;
        if self.eat_punct(":") { let _ = self.parse_type_annotation()?; }
        let body = self.parse_block()?;
        Ok(FuncDecl { name, params, body })
    }
    fn parse_var_decls(&mut self) -> Result<Vec<Stmt>, String> {
        self.bump();
        let mut out = Vec::new();
        loop {
            if self.is_punct("{") || self.is_punct("[") {
                return Err(self.terr("DESTRUCTURING_DECL", "unsupported TypeScript construct: destructuring declarations"));
            }
            let name = self.expect_ident("variable name")?;
            let ty = if self.eat_punct(":") { self.parse_type_annotation()? } else { None };
            let init = if self.eat_punct("=") { Some(self.parse_assign()?) } else { None };
            out.push(Stmt::Let { name, ty, init });
            if !self.eat_punct(",") { break; }
        }
        self.semi();
        Ok(out)
    }

    fn parse_block(&mut self) -> Result<Vec<Stmt>, String> {
        self.expect_punct("{")?;
        let mut out = Vec::new();
        while !self.is_punct("}") {
            if matches!(self.cur(), Tok::Eof) { return Err(self.err("unterminated block")); }
            out.push(self.parse_stmt()?);
        }
        self.expect_punct("}")?;
        Ok(out)
    }

    fn parse_stmt(&mut self) -> Result<Stmt, String> {
        if self.eat_punct(";") { return Ok(Stmt::Empty); }
        if self.is_punct("{") { return Ok(Stmt::Block(self.parse_block()?)); }
        if self.is_ident("let") || self.is_ident("const") || self.is_ident("var") {
            let ds = self.parse_var_decls()?;
            if ds.len() == 1 { return Ok(ds.into_iter().next().unwrap()); }
            return Ok(Stmt::Block(ds));
        }
        if self.eat_ident("if") {
            self.expect_punct("(")?;
            let cond = self.parse_expr()?;
            self.expect_punct(")")?;
            let then_s = self.parse_stmt_as_block()?;
            let else_s = if self.eat_ident("else") { self.parse_stmt_as_block()? } else { Vec::new() };
            return Ok(Stmt::If { cond, then_s, else_s });
        }
        if self.eat_ident("while") {
            self.expect_punct("(")?;
            let cond = self.parse_expr()?;
            self.expect_punct(")")?;
            let body = self.parse_stmt_as_block()?;
            return Ok(Stmt::While { cond, body });
        }
        if self.eat_ident("do") {
            let body = self.parse_stmt_as_block()?;
            if !self.eat_ident("while") { return Err(self.err("expected 'while' after do body")); }
            self.expect_punct("(")?;
            let cond = self.parse_expr()?;
            self.expect_punct(")")?;
            self.semi();
            return Ok(Stmt::DoWhile { body, cond });
        }
        if self.eat_ident("for") { return self.parse_for(); }
        if self.eat_ident("switch") {
            self.expect_punct("(")?;
            let disc = self.parse_expr()?;
            self.expect_punct(")")?;
            self.expect_punct("{")?;
            let mut items = Vec::new();
            while !self.is_punct("}") {
                if matches!(self.cur(), Tok::Eof) { return Err(self.err("unterminated switch")); }
                if self.eat_ident("case") {
                    let label = self.parse_expr()?;
                    self.expect_punct(":")?;
                    let mut body = Vec::new();
                    while !(self.is_ident("case") || self.is_ident("default") || self.is_punct("}")) {
                        if matches!(self.cur(), Tok::Eof) { return Err(self.err("unterminated switch case")); }
                        body.push(self.parse_stmt()?);
                    }
                    items.push(SwitchItem { labels: vec![label], body });
                } else if self.eat_ident("default") {
                    self.expect_punct(":")?;
                    let mut body = Vec::new();
                    while !(self.is_ident("case") || self.is_ident("default") || self.is_punct("}")) {
                        if matches!(self.cur(), Tok::Eof) { return Err(self.err("unterminated switch default")); }
                        body.push(self.parse_stmt()?);
                    }
                    items.push(SwitchItem { labels: Vec::new(), body });
                } else { return Err(self.err("expected 'case' or 'default' in switch")); }
            }
            self.expect_punct("}")?;
            return Ok(Stmt::Switch { disc, items });
        }
        if self.eat_ident("break") {
            let label = if matches!(self.cur(), Tok::Ident(_)) { Some(self.expect_ident("label")?) } else { None };
            self.semi();
            return Ok(Stmt::Break(label));
        }
        if self.eat_ident("continue") {
            let label = if matches!(self.cur(), Tok::Ident(_)) { Some(self.expect_ident("label")?) } else { None };
            self.semi();
            return Ok(Stmt::Continue(label));
        }
        if self.eat_ident("return") {
            let val = if self.is_punct(";") || self.is_punct("}") || matches!(self.cur(), Tok::Eof) {
                None
            } else { Some(self.parse_expr()?) };
            self.semi();
            return Ok(Stmt::Return(val));
        }
        if self.is_ident("function") {
            self.bump();
            let name = self.expect_ident("function name")?;
            let params = self.parse_params()?;
            if self.eat_punct(":") { let _ = self.parse_type_annotation()?; }
            let body = self.parse_block()?;
            let id = self.next_func_id; self.next_func_id += 1;
            return Ok(Stmt::FuncDecl { id, name, params, body });
        }
        if self.is_ident("class") { return Err(self.terr("NESTED_CLASS", "unsupported TypeScript construct: nested class declaration")); }
        for kw in ["throw", "try", "catch", "finally", "with", "debugger"] {
            if self.is_ident(kw) { return Err(self.terr(if kw == "throw" { "THROW" } else if kw == "try" || kw == "catch" || kw == "finally" { "TRY" } else { "SYNTAX" }, &format!("unsupported TypeScript construct: '{}'", kw))); }
        }
        if matches!(self.cur(), Tok::Ident(_)) && matches!(self.toks.get(self.pos + 1).map(|t| &t.tok), Some(Tok::Punct(":"))) {
            let label = self.expect_ident("label")?;
            self.bump();
            let inner = self.parse_stmt()?;
            return Ok(Stmt::Labeled(label, Box::new(inner)));
        }
        let e = self.parse_expr()?;
        self.semi();
        Ok(Stmt::Expr(e))
    }

    fn parse_stmt_as_block(&mut self) -> Result<Vec<Stmt>, String> {
        let s = self.parse_stmt()?;
        match s {
            Stmt::Block(v) => Ok(v),
            Stmt::Empty => Ok(Vec::new()),
            other => Ok(vec![other]),
        }
    }

    fn parse_for(&mut self) -> Result<Stmt, String> {
        self.expect_punct("(")?;
        if self.is_ident("let") || self.is_ident("const") || self.is_ident("var") {
            let save = self.pos;
            self.bump();
            if matches!(self.cur(), Tok::Ident(_)) {
                let name = self.expect_ident("loop variable")?;
                if self.eat_punct(":") { let _ = self.parse_type_annotation()?; }
                if self.eat_ident("of") {
                    let iter = self.parse_expr()?;
                    self.expect_punct(")")?;
                    let body = self.parse_stmt_as_block()?;
                    return Ok(Stmt::ForOf { var: name, iter, body });
                }
                if self.eat_ident("in") {
                    let iter = self.parse_expr()?;
                    self.expect_punct(")")?;
                    let body = self.parse_stmt_as_block()?;
                    return Ok(Stmt::ForIn { var: name, iter, body });
                }
            }
            self.pos = save;
        }
        let init = if self.is_punct(";") {
            self.bump(); None
        } else if self.is_ident("let") || self.is_ident("const") || self.is_ident("var") {
            let ds = self.parse_var_decls()?;
            Some(Box::new(if ds.len() == 1 { ds.into_iter().next().unwrap() } else { Stmt::Block(ds) }))
        } else {
            let e = self.parse_expr()?;
            self.expect_punct(";")?;
            Some(Box::new(Stmt::Expr(e)))
        };
        let cond = if self.is_punct(";") { None } else { Some(self.parse_expr()?) };
        self.expect_punct(";")?;
        let step = if self.is_punct(")") { None } else { Some(self.parse_expr()?) };
        self.expect_punct(")")?;
        let body = self.parse_stmt_as_block()?;
        Ok(Stmt::For { init, cond, step, body })
    }

    fn parse_expr(&mut self) -> Result<Expr, String> { self.parse_assign() }

    fn parse_assign(&mut self) -> Result<Expr, String> {
        if matches!(self.cur(), Tok::Ident(_)) {
            if let Some(Tok::Punct("=>")) = self.toks.get(self.pos + 1).map(|t| &t.tok) {
                let name = self.expect_ident("arrow parameter")?;
                self.bump();
                let id = self.next_func_id; self.next_func_id += 1;
                let body = if self.is_punct("{") { self.parse_block()? } else {
                    vec![Stmt::Return(Some(self.parse_assign()?))]
                };
                return Ok(Expr::Func { id, name: None, params: vec![Param { name, ty: None }], body });
            }
        }
        if self.is_punct("(") && self.paren_is_arrow() {
            let params = self.parse_params()?;
            if self.eat_punct(":") { let _ = self.parse_type_annotation_ex(true)?; }
            self.expect_punct("=>")?;
            let id = self.next_func_id; self.next_func_id += 1;
            let body = if self.is_punct("{") { self.parse_block()? } else {
                vec![Stmt::Return(Some(self.parse_assign()?))]
            };
            return Ok(Expr::Func { id, name: None, params, body });
        }
        let lhs = self.parse_cond()?;
        if let Some(op) = self.peek_assign_op() {
            self.bump();
            let rhs = self.parse_assign()?;
            return Ok(Expr::Assign(op, Box::new(lhs), Box::new(rhs)));
        }
        Ok(lhs)
    }
    fn paren_is_arrow(&self) -> bool {
        let mut i = self.pos;
        let mut depth = 0i32;
        while i < self.toks.len() {
            match &self.toks[i].tok {
                Tok::Punct("(") => depth += 1,
                Tok::Punct(")") => {
                    depth -= 1;
                    if depth == 0 { return matches!(self.toks.get(i + 1).map(|t| &t.tok), Some(Tok::Punct("=>"))); }
                }
                Tok::Eof => return false,
                _ => {}
            }
            i += 1;
        }
        false
    }
    fn peek_assign_op(&self) -> Option<AssignOp> {
        match self.cur() {
            Tok::Punct("=") => Some(AssignOp::Set),
            Tok::Punct("+=") => Some(AssignOp::Add),
            Tok::Punct("-=") => Some(AssignOp::Sub),
            Tok::Punct("*=") => Some(AssignOp::Mul),
            Tok::Punct("/=") => Some(AssignOp::Div),
            Tok::Punct("%=") => Some(AssignOp::Mod),
            Tok::Punct("&=") => Some(AssignOp::And),
            Tok::Punct("|=") => Some(AssignOp::Or),
            Tok::Punct("^=") => Some(AssignOp::Xor),
            Tok::Punct("<<=") => Some(AssignOp::Shl),
            Tok::Punct(">>=") => Some(AssignOp::Shr),
            _ => None,
        }
    }
    fn parse_cond(&mut self) -> Result<Expr, String> {
        let c = self.parse_bin(0)?;
        if self.eat_punct("?") {
            let a = self.parse_assign()?;
            self.expect_punct(":")?;
            let b = self.parse_assign()?;
            return Ok(Expr::Cond(Box::new(c), Box::new(a), Box::new(b)));
        }
        Ok(c)
    }
    fn bin_prec(tok: &Tok) -> Option<(BinOp, u8)> {
        match tok {
            Tok::Punct("||") => Some((BinOp::LOr, 1)),
            Tok::Punct("&&") => Some((BinOp::LAnd, 2)),
            Tok::Punct("|") => Some((BinOp::BitOr, 3)),
            Tok::Punct("^") => Some((BinOp::BitXor, 4)),
            Tok::Punct("&") => Some((BinOp::BitAnd, 5)),
            Tok::Punct("==") | Tok::Punct("===") => Some((BinOp::Eq, 6)),
            Tok::Punct("!=") | Tok::Punct("!==") => Some((BinOp::Ne, 6)),
            Tok::Punct("<") => Some((BinOp::Lt, 7)),
            Tok::Punct("<=") => Some((BinOp::Le, 7)),
            Tok::Punct(">") => Some((BinOp::Gt, 7)),
            Tok::Punct(">=") => Some((BinOp::Ge, 7)),
            Tok::Punct("<<") => Some((BinOp::Shl, 8)),
            Tok::Punct(">>") => Some((BinOp::Shr, 8)),
            Tok::Punct("+") => Some((BinOp::Add, 9)),
            Tok::Punct("-") => Some((BinOp::Sub, 9)),
            Tok::Punct("*") => Some((BinOp::Mul, 10)),
            Tok::Punct("/") => Some((BinOp::Div, 10)),
            Tok::Punct("%") => Some((BinOp::Mod, 10)),
            _ => None,
        }
    }
    fn parse_bin(&mut self, min_prec: u8) -> Result<Expr, String> {
        let mut lhs = self.parse_unary()?;
        loop {
            if self.is_ident("instanceof") { return Err(self.terr("INSTANCEOF", "unsupported TypeScript construct: instanceof")); }
            let Some((op, prec)) = Self::bin_prec(self.cur()) else { break; };
            if prec < min_prec { break; }
            self.bump();
            let rhs = self.parse_bin(prec + 1)?;
            lhs = Expr::Bin(op, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }
    fn parse_unary(&mut self) -> Result<Expr, String> {
        if self.eat_punct("!") { return Ok(Expr::Un(UnOp::Not, Box::new(self.parse_unary()?))); }
        if self.eat_punct("-") { return Ok(Expr::Un(UnOp::Neg, Box::new(self.parse_unary()?))); }
        if self.eat_punct("+") { return Ok(Expr::Un(UnOp::Pos, Box::new(self.parse_unary()?))); }
        if self.eat_punct("++") { return Ok(Expr::Update(IncDec::Inc, true, Box::new(self.parse_unary()?))); }
        if self.eat_punct("--") { return Ok(Expr::Update(IncDec::Dec, true, Box::new(self.parse_unary()?))); }
        if self.eat_punct("~") { return Err(self.terr("UNARY_OP", "unsupported TypeScript construct: bitwise not '~'")); }
        if self.is_ident("typeof") || self.is_ident("void") || self.is_ident("delete") || self.is_ident("await") {
            return Err(self.terr("UNARY_OP", "unsupported TypeScript construct: unary keyword"));
        }
        self.parse_postfix()
    }
    fn parse_postfix(&mut self) -> Result<Expr, String> {
        let mut e = self.parse_primary()?;
        loop {
            if self.eat_punct("(") {
                let mut args = Vec::new();
                while !self.is_punct(")") {
                    if matches!(self.cur(), Tok::Eof) { return Err(self.err("unterminated call")); }
                    args.push(self.parse_assign()?);
                    if !self.eat_punct(",") { break; }
                }
                self.expect_punct(")")?;
                e = Expr::Call(Box::new(e), args);
            } else if self.eat_punct(".") {
                let name = self.expect_ident("property name")?;
                e = Expr::Member(Box::new(e), name);
            } else if self.eat_punct("[") {
                let idx = self.parse_expr()?;
                self.expect_punct("]")?;
                e = Expr::Index(Box::new(e), Box::new(idx));
            } else if self.eat_punct("++") {
                e = Expr::Update(IncDec::Inc, false, Box::new(e));
            } else if self.eat_punct("--") {
                e = Expr::Update(IncDec::Dec, false, Box::new(e));
            } else { break; }
        }
        Ok(e)
    }
    fn parse_primary(&mut self) -> Result<Expr, String> {
        let line = self.line();
        match self.bump() {
            Tok::Int(s) => {
                let v = if let Some(h) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
                    u64::from_str_radix(h, 16).map_err(|_| format!("front/general-ts line {}: bad hex literal {}", line, s))? as f64
                } else if let Some(b) = s.strip_prefix("0b").or_else(|| s.strip_prefix("0B")) {
                    u64::from_str_radix(b, 2).map_err(|_| format!("front/general-ts line {}: bad binary literal {}", line, s))? as f64
                } else {
                    s.parse::<f64>().map_err(|_| format!("front/general-ts line {}: bad number {}", line, s))?
                };
                Ok(Expr::Num(v))
            }
            Tok::Float(s) => {
                let v = s.parse::<f64>().map_err(|_| format!("front/general-ts line {}: bad number {}", line, s))?;
                Ok(Expr::Num(v))
            }
            Tok::Str(s) => Ok(Expr::Str(s)),
            Tok::Template(s) => Ok(Expr::Template(s)),
            Tok::Ident(name) => {
                match name.as_str() {
                    "true" => Ok(Expr::Bool(true)),
                    "false" => Ok(Expr::Bool(false)),
                    "this" => Ok(Expr::This),
                    "super" => Ok(Expr::Super),
                    "null" | "undefined" => Err(format!("front/general-ts line {}: E_TS_VALUE: unsupported TypeScript construct: {} value", line, name)),
                    "new" => self.parse_new(),
                    "function" => {
                        let fname = if matches!(self.cur(), Tok::Ident(_)) { Some(self.expect_ident("function name")?) } else { None };
                        let params = self.parse_params()?;
                        if self.eat_punct(":") { let _ = self.parse_type_annotation()?; }
                        let body = self.parse_block()?;
                        let id = self.next_func_id; self.next_func_id += 1;
                        Ok(Expr::Func { id, name: fname, params, body })
                    }
                    _ => Ok(Expr::Ident(name)),
                }
            }
            Tok::Punct("(") => {
                let e = self.parse_expr()?;
                self.expect_punct(")")?;
                Ok(e)
            }
            Tok::Punct("[") => {
                let mut elems = Vec::new();
                while !self.is_punct("]") {
                    if matches!(self.cur(), Tok::Eof) { return Err(self.err("unterminated array literal")); }
                    elems.push(self.parse_assign()?);
                    if !self.eat_punct(",") { break; }
                }
                self.expect_punct("]")?;
                Ok(Expr::ArrayLit(elems))
            }
            Tok::Punct("{") => Err(format!("front/general-ts line {}: E_TS_OBJECT_LITERAL: unsupported TypeScript construct: object literal", line)),
            other => Err(format!("front/general-ts line {}: E_TS_SYNTAX: unexpected token {:?} in expression", line, other)),
        }
    }
    fn parse_new(&mut self) -> Result<Expr, String> {
        let class = self.expect_ident("class name after new")?;
        self.expect_punct("(")?;
        let mut args = Vec::new();
        while !self.is_punct(")") {
            if matches!(self.cur(), Tok::Eof) { return Err(self.err("unterminated new expression")); }
            args.push(self.parse_assign()?);
            if !self.eat_punct(",") { break; }
        }
        self.expect_punct(")")?;
        let elem = match class.as_str() {
            "Float32Array" => Some(ArrKind::Float32),
            "Uint16Array" => Some(ArrKind::Uint16),
            "Uint8Array" => Some(ArrKind::Uint8),
            _ => None,
        };
        if let Some(elem) = elem {
            if args.len() != 1 {
                return Err(format!("front/general-ts line {}: {} constructor expects one length argument", self.line(), class));
            }
            return Ok(Expr::NewArray { elem, len: Box::new(args.into_iter().next().unwrap()) });
        }
        if class == "Array" {
            if args.len() != 1 {
                return Err(format!("front/general-ts line {}: Array constructor expects one length argument", self.line()));
            }
            let len = args.into_iter().next().unwrap();
            return Ok(Expr::New { class: "__Array".into(), args: vec![len] });
        }
        Ok(Expr::New { class, args })
    }
}

fn p_is_lparen(t: Option<&crate::front::host_lex::LexTok>) -> bool {
    matches!(t.map(|x| &x.tok), Some(Tok::Punct("(")))
}
// ============================================================================
// 3. Program preparation: classes, layouts, virtual wrappers, closure table
// ============================================================================

#[derive(Clone, Debug, PartialEq)]
enum Ty { Num, Bool, Obj(usize), Arr, ObjArr(usize), TArr(u8), Func, Unknown }

#[derive(Clone)]
struct FieldSlot {
    name: String,
    ty: Ty,
    default: Option<Expr>,
    owner: usize,
}

#[derive(Clone)]
struct ClassInfo {
    name: String,
    base: Option<usize>,
    root: usize,
    own_methods: HashMap<String, MethodDecl>,
    ctor: Option<MethodDecl>,
    declared_fields: Vec<FieldDecl>,
    declared_ty: HashMap<String, Ty>,
}

#[derive(Clone)]
struct TopFnInfo {
    lila_name: String,
    params: Vec<Param>,
    body: Vec<Stmt>,
    is_system: bool,
}

#[derive(Clone)]
struct ClosureEntry {
    id: u32,
    arity: usize,
    call_name: String,
    compiled: bool,
    arrow_id: Option<usize>,
    top_name: Option<String>,
}

#[derive(Clone)]
struct ArrowMeta {
    params: Vec<Param>,
    body: Vec<Stmt>,
    lila_name: String,
    closure_id: u32,
}

#[derive(Clone)]
struct GlobalInfo {
    name: String,
    lila_name: String,
    ty: Ty,
    init: Option<Expr>,
}

struct ProgramCompiler {
    prog: TsProgram,
    classes: Vec<ClassInfo>,
    class_by_name: HashMap<String, usize>,
    layouts: Vec<Vec<FieldSlot>>,
    roots: Vec<usize>,
    virtual_wrappers: HashMap<(usize, String), String>,
    direct_methods: HashMap<(usize, String), (usize, String)>,
    top_fns: HashMap<String, TopFnInfo>,
    top_fn_order: Vec<String>,
    closure_entries: Vec<ClosureEntry>,
    arrow_meta: HashMap<usize, ArrowMeta>,
    arrow_compiled: HashSet<usize>,
    closures_text: Vec<String>,
    globals: Vec<GlobalInfo>,
    global_ty: HashMap<String, Ty>,
    global_lila: HashMap<String, String>,
    fn_texts: Vec<String>,
    next_uid: usize,
    arity_helpers_needed: HashSet<usize>,
}

fn sanitize_ident(s: &str) -> String {
    let mut out = String::new();
    for (i, c) in s.chars().enumerate() {
        if c.is_ascii_alphanumeric() || c == '_' {
            if i == 0 && c.is_ascii_digit() { out.push('_'); }
            out.push(c);
        } else { out.push('_'); }
    }
    if out.is_empty() { out.push('_'); }
    out
}
fn flit(v: f64) -> String {
    if !v.is_finite() { return "0.0f".to_string(); }
    let f = v as f32;
    if f == 0.0 { return "0.0f".to_string(); }
    let mut s = format!("{:?}", f);
    s.push('f');
    s
}

fn collect_arrows_expr(e: &Expr, out: &mut HashMap<usize, ArrowMeta>, next_closure: &mut u32) {
    match e {
        Expr::Func { id, params, body, .. } => {
            let cid = *next_closure; *next_closure += 1;
            out.insert(*id, ArrowMeta {
                params: params.clone(), body: body.clone(),
                lila_name: format!("__lam_{}", id), closure_id: cid,
            });
            for s in body { collect_arrows_stmt(s, out, next_closure); }
        }
        Expr::Un(_, a) | Expr::Update(_, _, a) => collect_arrows_expr(a, out, next_closure),
        Expr::Bin(_, a, b) | Expr::Assign(_, a, b) | Expr::Index(a, b) => {
            collect_arrows_expr(a, out, next_closure); collect_arrows_expr(b, out, next_closure);
        }
        Expr::Cond(a, b, c) => {
            collect_arrows_expr(a, out, next_closure); collect_arrows_expr(b, out, next_closure); collect_arrows_expr(c, out, next_closure);
        }
        Expr::Call(f, args) => {
            collect_arrows_expr(f, out, next_closure);
            for a in args { collect_arrows_expr(a, out, next_closure); }
        }
        Expr::Member(a, _) => collect_arrows_expr(a, out, next_closure),
        Expr::New { args, .. } => for a in args { collect_arrows_expr(a, out, next_closure); },
        Expr::NewArray { len, .. } => collect_arrows_expr(len, out, next_closure),
        Expr::ArrayLit(xs) => for x in xs { collect_arrows_expr(x, out, next_closure); },
        _ => {}
    }
}
fn collect_arrows_stmt(s: &Stmt, out: &mut HashMap<usize, ArrowMeta>, next_closure: &mut u32) {
    match s {
        Stmt::Let { init: Some(e), .. } => collect_arrows_expr(e, out, next_closure),
        Stmt::Expr(e) => collect_arrows_expr(e, out, next_closure),
        Stmt::Block(v) => for x in v { collect_arrows_stmt(x, out, next_closure); },
        Stmt::If { cond, then_s, else_s } => {
            collect_arrows_expr(cond, out, next_closure);
            for x in then_s { collect_arrows_stmt(x, out, next_closure); }
            for x in else_s { collect_arrows_stmt(x, out, next_closure); }
        }
        Stmt::While { cond, body } => {
            collect_arrows_expr(cond, out, next_closure);
            for x in body { collect_arrows_stmt(x, out, next_closure); }
        }
        Stmt::DoWhile { body, cond } => {
            for x in body { collect_arrows_stmt(x, out, next_closure); }
            collect_arrows_expr(cond, out, next_closure);
        }
        Stmt::For { init, cond, step, body } => {
            if let Some(i) = init { collect_arrows_stmt(i, out, next_closure); }
            if let Some(c) = cond { collect_arrows_expr(c, out, next_closure); }
            if let Some(c) = step { collect_arrows_expr(c, out, next_closure); }
            for x in body { collect_arrows_stmt(x, out, next_closure); }
        }
        Stmt::ForOf { iter, body, .. } | Stmt::ForIn { iter, body, .. } => {
            collect_arrows_expr(iter, out, next_closure);
            for x in body { collect_arrows_stmt(x, out, next_closure); }
        }
        Stmt::Switch { disc, items } => {
            collect_arrows_expr(disc, out, next_closure);
            for it in items {
                for l in &it.labels { collect_arrows_expr(l, out, next_closure); }
                for x in &it.body { collect_arrows_stmt(x, out, next_closure); }
            }
        }
        Stmt::Return(Some(e)) => collect_arrows_expr(e, out, next_closure),
        Stmt::Labeled(_, inner) => collect_arrows_stmt(inner, out, next_closure),
        Stmt::FuncDecl { id, params, body, .. } => {
            let cid = *next_closure; *next_closure += 1;
            out.insert(*id, ArrowMeta {
                params: params.clone(), body: body.clone(),
                lila_name: format!("__lam_{}", id), closure_id: cid,
            });
            for x in body { collect_arrows_stmt(x, out, next_closure); }
        }
        _ => {}
    }
}

fn collect_arrows_prog(p: &TsProgram, out: &mut HashMap<usize, ArrowMeta>, next_closure: &mut u32) {
    for f in &p.funcs { for s in &f.body { collect_arrows_stmt(s, out, next_closure); } }
    for c in &p.classes {
        if let Some(ct) = &c.ctor { for s in &ct.body { collect_arrows_stmt(s, out, next_closure); } }
        for m in &c.methods { for s in &m.body { collect_arrows_stmt(s, out, next_closure); } }
        for f in &c.fields { if let Some(e) = &f.default { collect_arrows_expr(e, out, next_closure); } }
    }
    for g in &p.globals { if let Some(e) = &g.init { collect_arrows_expr(e, out, next_closure); } }
    for s in &p.init_stmts { collect_arrows_stmt(s, out, next_closure); }
}

fn expr_has_func(e: &Expr) -> bool {
    match e {
        Expr::Func { .. } => true,
        Expr::Un(_, a) | Expr::Update(_, _, a) | Expr::Member(a, _) => expr_has_func(a),
        Expr::Bin(_, a, b) | Expr::Assign(_, a, b) | Expr::Index(a, b) => expr_has_func(a) || expr_has_func(b),
        Expr::Cond(a, b, c) => expr_has_func(a) || expr_has_func(b) || expr_has_func(c),
        Expr::Call(f, args) => expr_has_func(f) || args.iter().any(expr_has_func),
        Expr::New { args, .. } => args.iter().any(expr_has_func),
        Expr::NewArray { len, .. } => expr_has_func(len),
        Expr::ArrayLit(xs) => xs.iter().any(expr_has_func),
        _ => false,
    }
}
fn stmts_have_func(stmts: &[Stmt]) -> bool {
    for s in stmts {
        let hit = match s {
            Stmt::Let { init: Some(e), .. } => expr_has_func(e),
            Stmt::Expr(e) => expr_has_func(e),
            Stmt::Block(v) => stmts_have_func(v),
            Stmt::If { cond, then_s, else_s } => expr_has_func(cond) || stmts_have_func(then_s) || stmts_have_func(else_s),
            Stmt::While { cond, body } => expr_has_func(cond) || stmts_have_func(body),
            Stmt::DoWhile { body, cond } => stmts_have_func(body) || expr_has_func(cond),
            Stmt::For { init, cond, step, body } => init.as_ref().map(|i| stmts_have_func(std::slice::from_ref(&**i))).unwrap_or(false) || cond.as_ref().map(expr_has_func).unwrap_or(false) || step.as_ref().map(expr_has_func).unwrap_or(false) || stmts_have_func(body),
            Stmt::ForOf { iter, body, .. } | Stmt::ForIn { iter, body, .. } => expr_has_func(iter) || stmts_have_func(body),
            Stmt::Switch { disc, items } => expr_has_func(disc) || items.iter().any(|it| it.labels.iter().any(expr_has_func) || stmts_have_func(&it.body)),
            Stmt::Return(Some(e)) => expr_has_func(e),
            Stmt::Labeled(_, inner) => stmts_have_func(std::slice::from_ref(&**inner)),
            Stmt::FuncDecl { .. } => true,
            _ => false,
        };
        if hit { return true; }
    }
    false
}

fn ty_from_annotation(t: &Option<String>, classes: &HashMap<String, usize>) -> Ty {
    match t.as_deref() {
        None => Ty::Unknown,
        Some("number") | Some("float") | Some("f32") => Ty::Num,
        Some("boolean") | Some("bool") => Ty::Bool,
        Some("Float32Array") => Ty::TArr(0),
        Some("Uint16Array") => Ty::TArr(1),
        Some("Uint8Array") => Ty::TArr(2),
        Some(x) if x.ends_with("[]") => {
            let base = &x[..x.len() - 2];
            classes.get(base).map(|c| Ty::ObjArr(*c)).unwrap_or(Ty::Arr)
        }
        Some(x) if x == "Array" => Ty::Arr,
        Some("void") | Some("any") | Some("unknown") => Ty::Unknown,
        Some(other) => classes.get(other).map(|c| Ty::Obj(*c)).unwrap_or(Ty::Unknown),
    }
}

fn infer_expr_ty(e: &Expr, vars: &HashMap<String, Ty>, globals: &HashMap<String, Ty>,
                 classes: &HashMap<String, usize>, methods: &HashMap<String, Ty>) -> Ty {
    match e {
        Expr::Num(_) => Ty::Num,
        Expr::Bool(_) => Ty::Bool,
        Expr::Ident(n) => vars.get(n).cloned().or_else(|| globals.get(n).cloned()).unwrap_or(Ty::Unknown),
        Expr::Un(UnOp::Not, _) => Ty::Bool,
        Expr::Un(_, a) => infer_expr_ty(a, vars, globals, classes, methods),
        Expr::Bin(op, a, b) => match op {
            BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge | BinOp::Eq | BinOp::Ne | BinOp::LAnd | BinOp::LOr => Ty::Bool,
            _ => {
                let ta = infer_expr_ty(a, vars, globals, classes, methods);
                let tb = infer_expr_ty(b, vars, globals, classes, methods);
                if ta == Ty::Unknown { tb } else { ta }
            }
        },
        Expr::Cond(_, a, b) => {
            let ta = infer_expr_ty(a, vars, globals, classes, methods);
            if ta != Ty::Unknown { ta } else { infer_expr_ty(b, vars, globals, classes, methods) }
        }
        Expr::ArrayLit(elems) => {
            let mut elem: Option<Ty> = None;
            for el in elems {
                let t = infer_expr_ty(el, vars, globals, classes, methods);
                match &t {
                    Ty::Unknown => {}
                    _ => {
                        if elem.is_none() { elem = Some(t); }
                        else if elem.as_ref() != Some(&t) { return Ty::Arr; }
                    }
                }
            }
            match elem { Some(Ty::Obj(c)) => Ty::ObjArr(c), _ => Ty::Arr }
        }
        Expr::NewArray { elem, .. } => Ty::TArr(match elem { ArrKind::Float32 => 0, ArrKind::Uint16 => 1, ArrKind::Uint8 => 2 }),
        Expr::New { class, .. } => {
            if class == "__Array" { Ty::Arr }
            else { classes.get(class).map(|c| Ty::Obj(*c)).unwrap_or(Ty::Unknown) }
        }
        Expr::Func { .. } => Ty::Func,
        Expr::This => vars.get("this").cloned().unwrap_or(Ty::Unknown),
        Expr::Assign(_, _, b) => infer_expr_ty(b, vars, globals, classes, methods),
        Expr::Call(callee, _) => {
            if let Expr::Ident(n) = &**callee {
                if let Some(t) = methods.get(n) { return t.clone(); }
            }
            if let Expr::Member(base, name) = &**callee {
                let bt = infer_expr_ty(base, vars, globals, classes, methods);
                if name == "pop" {
                    if let Ty::ObjArr(c) = bt { return Ty::Obj(c); }
                    if let Ty::TArr(_) = bt { return Ty::Num; }
                }
                if name == "length" { return Ty::Num; }
                if matches!(bt, Ty::ObjArr(_)) && name == "push" { return Ty::Num; }
            }
            Ty::Num
        }
        Expr::Member(base, name) => {
            let bt = infer_expr_ty(base, vars, globals, classes, methods);
            match (&bt, name.as_str()) {
                (Ty::Obj(c), _) => {
                    let _ = c;
                    Ty::Num
                }
                (Ty::Arr | Ty::ObjArr(_) | Ty::TArr(_), "length") => Ty::Num,
                _ => Ty::Num,
            }
        }
        Expr::Index(base, _) => {
            let bt = infer_expr_ty(base, vars, globals, classes, methods);
            if let Ty::ObjArr(c) = bt { Ty::Obj(c) } else { Ty::Num }
        }
        Expr::Update(_, _, a) => infer_expr_ty(a, vars, globals, classes, methods),
        _ => Ty::Unknown,
    }
}

impl ProgramCompiler {
    fn new(prog: TsProgram) -> Result<ProgramCompiler, String> {
        let mut class_by_name = HashMap::new();
        for (i, c) in prog.classes.iter().enumerate() {
            if class_by_name.insert(c.name.clone(), i).is_some() {
                return Err(format!("front/general-ts: duplicate class '{}'", c.name));
            }
        }
        let mut classes = Vec::new();
        for (i, c) in prog.classes.iter().enumerate() {
            let base = match &c.base {
                Some(b) => Some(*class_by_name.get(b).ok_or_else(|| format!("front/general-ts: class '{}' extends unknown class '{}'", c.name, b))?),
                None => None,
            };
            let mut own_methods = HashMap::new();
            for m in &c.methods { own_methods.insert(m.name.clone(), m.clone()); }
            let mut declared_ty = HashMap::new();
            for f in &c.fields { declared_ty.insert(f.name.clone(), ty_from_annotation(&f.ty, &class_by_name)); }
            let mut root = i;
            let mut guard = 0;
            while let Some(b) = classes.get(root).and_then(|x: &ClassInfo| x.base) {
                root = b; guard += 1;
                if guard > 64 { return Err(format!("front/general-ts: cyclic inheritance near '{}'", c.name)); }
            }
            classes.push(ClassInfo {
                name: c.name.clone(), base, root,
                own_methods, ctor: c.ctor.clone(),
                declared_fields: c.fields.clone(), declared_ty,
            });
        }
        let mut roots = Vec::new();
        for i in 0..classes.len() { if classes[i].base.is_none() { roots.push(i); } }
        for i in 0..classes.len() {
            let mut root = i;
            let mut guard = 0;
            while let Some(b) = classes[root].base { root = b; guard += 1; if guard > 64 { break; } }
            classes[i].root = root;
        }
        let mut layouts: Vec<Vec<FieldSlot>> = vec![Vec::new(); classes.len()];
        fn compute_layout(cid: usize, classes: &[ClassInfo], layouts: &mut Vec<Vec<FieldSlot>>, class_by_name: &HashMap<String, usize>) -> Result<(), String> {
            if !layouts[cid].is_empty() && !classes[cid].declared_fields.is_empty() { return Ok(()); }
            if !layouts[cid].is_empty() && classes[cid].declared_fields.is_empty() { return Ok(()); }
            let mut slots = if let Some(b) = classes[cid].base {
                compute_layout(b, classes, layouts, class_by_name)?;
                layouts[b].clone()
            } else { Vec::new() };
            for f in &classes[cid].declared_fields {
                let ty = ty_from_annotation(&f.ty, class_by_name);
                if let Some(existing) = slots.iter_mut().find(|s| s.name == f.name) {
                    existing.ty = ty;
                    existing.default = f.default.clone();
                    existing.owner = cid;
                } else {
                    slots.push(FieldSlot { name: f.name.clone(), ty, default: f.default.clone(), owner: cid });
                }
            }
            layouts[cid] = slots;
            Ok(())
        }
        for i in 0..classes.len() { compute_layout(i, &classes, &mut layouts, &class_by_name)?; }

        let mut top_fns = HashMap::new();
        let mut top_fn_order = Vec::new();
        for f in &prog.funcs {
            if top_fns.contains_key(&f.name) { return Err(format!("front/general-ts: duplicate function '{}'", f.name)); }
            let is_system = matches!(f.name.as_str(), "init" | "update" | "draw");
            if is_system && !f.params.is_empty() {
                return Err(format!("front/general-ts: system function '{}' must take no parameters", f.name));
            }
            let lila_name = if is_system { f.name.clone() } else { format!("__fn_{}", sanitize_ident(&f.name)) };
            top_fns.insert(f.name.clone(), TopFnInfo { lila_name: lila_name.clone(), params: f.params.clone(), body: f.body.clone(), is_system });
            top_fn_order.push(f.name.clone());
        }

        let mut closure_entries: Vec<ClosureEntry> = Vec::new();
        let mut top_wrappers: Vec<(u32, String, Vec<Param>, String)> = Vec::new();
        for name in &top_fn_order {
            let info = &top_fns[name];
            if info.is_system { continue; }
            let id = closure_entries.len() as u32;
            let wrapper = format!("__cw_{}", id);
            closure_entries.push(ClosureEntry {
                id, arity: info.params.len(), call_name: wrapper.clone(),
                compiled: true, arrow_id: None, top_name: Some(name.clone()),
            });
            top_wrappers.push((id, wrapper, info.params.clone(), info.lila_name.clone()));
        }
        let mut arrow_meta = HashMap::new();
        let mut next_closure = closure_entries.len() as u32;
        collect_arrows_prog(&prog, &mut arrow_meta, &mut next_closure);
        let mut arrow_ids: Vec<usize> = arrow_meta.keys().cloned().collect();
        arrow_ids.sort();
        for aid in arrow_ids {
            let m = arrow_meta.get(&aid).unwrap().clone();
            closure_entries.push(ClosureEntry {
                id: m.closure_id, arity: m.params.len(), call_name: m.lila_name.clone(),
                compiled: false, arrow_id: Some(aid), top_name: None,
            });
        }

        let mut globals = Vec::new();
        let mut global_ty = HashMap::new();
        let mut global_lila = HashMap::new();
        for g in &prog.globals {
            if globals.iter().any(|x: &GlobalInfo| x.name == g.name) {
                return Err(format!("front/general-ts: duplicate global '{}'", g.name));
            }
            let lname = format!("g_{}", sanitize_ident(&g.name));
            let mut ty = ty_from_annotation(&g.ty, &class_by_name);
            if ty == Ty::Unknown {
                if let Some(init) = &g.init {
                    ty = infer_expr_ty(init, &HashMap::new(), &global_ty, &class_by_name, &HashMap::new());
                }
            }
            globals.push(GlobalInfo { name: g.name.clone(), lila_name: lname.clone(), ty: ty.clone(), init: g.init.clone() });
            global_ty.insert(g.name.clone(), ty);
            global_lila.insert(g.name.clone(), lname);
        }

        let mut pc = ProgramCompiler {
            prog, classes, class_by_name, layouts, roots,
            virtual_wrappers: HashMap::new(), direct_methods: HashMap::new(),
            top_fns, top_fn_order, closure_entries, arrow_meta, arrow_compiled: HashSet::new(),
            closures_text: Vec::new(), globals, global_ty, global_lila, fn_texts: Vec::new(),
            next_uid: 1, arity_helpers_needed: HashSet::new(),
        };
        pc.build_virtual_tables()?;
        let wrappers: Vec<String> = top_wrappers.into_iter()
            .map(|(_, wrapper, params, target)| pc.emit_top_wrapper(&wrapper, &params, &target))
            .collect();
        pc.closures_text.extend(wrappers);
        Ok(pc)
    }

    fn emit_top_wrapper(&self, wrapper: &str, params: &[Param], target: &str) -> String {
        let mut sig = String::from("__par: f32");
        let mut args = Vec::new();
        for i in 0..params.len() {
            sig.push_str(&format!(", __p{}: f32", i));
            args.push(format!("__p{}", i));
        }
        format!("fn {}({}) {{ return {}({}); }}", wrapper, sig, target, args.join(", "))
    }

    fn resolve_method(&self, cid: usize, name: &str) -> Option<(usize, MethodDecl)> {
        if let Some(m) = self.classes[cid].own_methods.get(name) { return Some((cid, m.clone())); }
        if let Some(b) = self.classes[cid].base { return self.resolve_method(b, name); }
        None
    }
    fn method_lila_name(&self, owner: usize, name: &str) -> String {
        format!("__m_{}_{}", sanitize_ident(&self.classes[owner].name), sanitize_ident(name))
    }
    fn ctor_lila_name(&self, cid: usize) -> String {
        format!("__ctor_{}", sanitize_ident(&self.classes[cid].name))
    }
    fn build_virtual_tables(&mut self) -> Result<(), String> {
        let mut method_names: Vec<String> = Vec::new();
        for c in &self.classes {
            for m in c.own_methods.keys() {
                if !method_names.contains(m) { method_names.push(m.clone()); }
            }
        }
        for &root in &self.roots.clone() {
            let hierarchy: Vec<usize> = (0..self.classes.len()).filter(|&i| self.classes[i].root == root).collect();
            for mname in &method_names {
                let mut resolved: Vec<(usize, usize, MethodDecl)> = Vec::new();
                let mut arities: HashSet<usize> = HashSet::new();
                for &cid in &hierarchy {
                    if let Some((owner, decl)) = self.resolve_method(cid, mname) {
                        arities.insert(decl.params.len());
                        resolved.push((cid, owner, decl));
                    }
                }
                if resolved.is_empty() { continue; }
                if arities.len() > 1 {
                    return Err(format!("front/general-ts: method '{}' overrides with differing arity", mname));
                }
                let mut owners: HashSet<usize> = HashSet::new();
                for (_, owner, _) in &resolved { owners.insert(*owner); }
                if owners.len() == 1 {
                    let owner = *owners.iter().next().unwrap();
                    let lname = self.method_lila_name(owner, mname);
                    for (cid, _, _) in &resolved {
                        self.direct_methods.insert((*cid, mname.clone()), (owner, lname.clone()));
                    }
                } else {
                    let arity = *arities.iter().next().unwrap();
                    let wname = format!("__virt_{}_{}", sanitize_ident(&self.classes[root].name), sanitize_ident(mname));
                    let mut sig = String::from("__vo: f32");
                    let mut args: Vec<String> = Vec::new();
                    for i in 0..arity { sig.push_str(&format!(", __p{}: f32", i)); args.push(format!("__p{}", i)); }
                    let mut body = String::new();
                    for (cid, owner, _) in &resolved {
                        let call = self.method_lila_name(*owner, mname);
                        let mut all = vec!["__vo".to_string()];
                        all.extend(args.iter().cloned());
                        body.push_str(&format!("  if (__mem[int(__vo)] == {}.0f) {{ return {}({}); }}\n", cid + 1, call, all.join(", ")));
                    }
                    body.push_str("  return 0.0f;\n");
                    self.virtual_wrappers.insert((root, mname.clone()), wname.clone());
                    self.fn_texts.push(format!("fn {}({}) {{\n{}}}", wname, sig, body));
                    for (cid, _, _) in &resolved {
                        self.direct_methods.insert((*cid, mname.clone()), (root, wname.clone()));
                    }
                }
            }
        }
        Ok(())
    }
    fn fresh_lila(&mut self, prefix: &str) -> String {
        let u = self.next_uid; self.next_uid += 1; format!("{}_{}", prefix, u)
    }
}
// ============================================================================
// 4. Function-level CFG compiler
// ============================================================================

#[derive(Clone)]
struct VarInfo {
    lila: String,
    ty: Ty,
    env_slot: Option<u32>,
}

#[derive(Clone)]
struct ScopeFrame {
    vars: HashMap<String, VarInfo>,
    has_env: bool,
    is_closure: bool,
}

#[derive(Clone)]
struct VarRef {
    lval: String,
    ty: Ty,
}

#[derive(Clone)]
enum CTerm {
    Goto(usize),
    Branch(String, usize, usize),
    Return(Option<String>),
}

struct CBlock {
    stmts: Vec<String>,
    term: Option<CTerm>,
}

#[derive(Clone)]
struct Ctrl {
    label: Option<String>,
    break_bb: usize,
    continue_bb: Option<usize>,
}

struct FunctionCompiler<'a> {
    pc: &'a mut ProgramCompiler,
    scopes: Vec<ScopeFrame>,
    is_closure: bool,
    is_void: bool,
    method_class: Option<usize>,
    in_ctor: bool,
    in_super_ctor: bool,
    blocks: Vec<CBlock>,
    cur: usize,
    decls: Vec<String>,
    prelude: Vec<String>,
    has_env: bool,
    env_slots: u32,
    lila_params: Vec<(String, Ty)>,
    ctrl: Vec<Ctrl>,
    forin_key: Option<String>,
    forin_field: Option<String>,
    hoist_done: bool,
    hoisted: HashSet<usize>,
}

#[derive(Clone)]
struct LocalScan {
    vars: Vec<(String, Ty, Option<String>)>, // name, inferred/annotated ty, annotation
}

impl<'a> FunctionCompiler<'a> {
    fn new(
        pc: &'a mut ProgramCompiler,
        parent_scopes: Vec<ScopeFrame>,
        lila_fn_name: String,
        params: &[Param],
        body: &[Stmt],
        is_closure: bool,
        is_void: bool,
        method_class: Option<usize>,
        in_ctor: bool,
        extra_has_func: bool,
    ) -> Result<FunctionCompiler<'a>, String> {
        let has_env = extra_has_func || stmts_have_func(body);
        let mut lila_params: Vec<(String, Ty)> = Vec::new();
        let mut var_order: Vec<(String, String, Ty, Option<String>)> = Vec::new(); // ts name, lila param if param, ty, annotation
        if is_closure {
            lila_params.push(("__par".to_string(), Ty::Num));
        }
        if !is_closure {
            if let Some(cid) = method_class {
                lila_params.push(("__this".to_string(), Ty::Obj(cid)));
                var_order.push(("this".to_string(), "__this".to_string(), Ty::Obj(cid), None));
            }
        }
        for (i, p) in params.iter().enumerate() {
            let lila = format!("a{}", i);
            let mut ty = ty_from_annotation(&p.ty, &pc.class_by_name);
            if ty == Ty::Unknown {
                // try to infer from how it is used is left as Unknown/Num at use time
                ty = Ty::Unknown;
            }
            lila_params.push((lila.clone(), Ty::Num));
            var_order.push((p.name.clone(), lila, ty, p.ty.clone()));
        }
        // collect locals (not descending into nested function bodies)
        let mut known: HashMap<String, Ty> = HashMap::new();
        for (n, l, t, _) in &var_order { let _ = l; known.insert(n.clone(), t.clone()); }
        let mut local_specs: Vec<(String, Ty, Option<String>)> = Vec::new();
        scan_locals(body, &mut known, &pc.global_ty, &pc.class_by_name, &mut local_specs);
        refine_array_types(body, &mut local_specs, &mut known, &pc.global_ty, &pc.class_by_name);
        let mut vars: HashMap<String, VarInfo> = HashMap::new();
        let mut decls: Vec<String> = Vec::new();
        let mut env_slot_next: u32 = 1;
        let mut param_copy_candidates: Vec<String> = Vec::new();
        // params / this
        for (ts_name, lila, ty, _ann) in &var_order {
            let info = if has_env {
                let slot = env_slot_next; env_slot_next += 1;
                // still declare nothing for env vars
                VarInfo { lila: lila.clone(), ty: ty.clone(), env_slot: Some(slot) }
            } else {
                if !lila.starts_with("__par") && lila != "__this" {
                    // param name is in the LILA signature already
                }
                VarInfo { lila: lila.clone(), ty: ty.clone(), env_slot: None }
            };
            vars.insert(ts_name.clone(), info);
            if lila != "__par" { param_copy_candidates.push(lila.clone()); }
        }
        // locals
        for (name, ty, _ann) in local_specs {
            if vars.contains_key(&name) {
                // assignment-style redeclaration: update type if previously Unknown
                if let Some(v) = vars.get_mut(&name) {
                    if v.ty == Ty::Unknown && ty != Ty::Unknown { v.ty = ty; }
                }
                continue;
            }
            let info = if has_env {
                let slot = env_slot_next; env_slot_next += 1;
                VarInfo { lila: String::new(), ty, env_slot: Some(slot) }
            } else {
                let lila = pc.fresh_lila("v");
                decls.push(lila.clone());
                VarInfo { lila, ty, env_slot: None }
            };
            vars.insert(name, info);
        }
        let frame = ScopeFrame { vars, has_env, is_closure };
        let mut scopes = parent_scopes;
        scopes.push(frame);
        let mut fc = FunctionCompiler {
            pc, scopes, is_closure, is_void, method_class, in_ctor, in_super_ctor: false,
            blocks: vec![CBlock { stmts: Vec::new(), term: None }], cur: 0,
            decls, prelude: Vec::new(), has_env, env_slots: env_slot_next, lila_params, ctrl: Vec::new(),
            forin_key: None, forin_field: None,
            hoist_done: false, hoisted: HashSet::new(),
        };
        // prologue: allocate env and copy params into their env slots
        if has_env {
            fc.prelude.push(format!("let __env = __js_alloc({});", flit(fc.env_slots as f64)));
            let parent_src = if is_closure { "__par" } else { "0.0f" };
            fc.prelude.push(format!("__mem[int(__env)] = {};", parent_src));
            let cur = fc.scopes.len() - 1;
            let mut pairs: Vec<(String, u32)> = fc.scopes[cur].vars.values()
                .filter_map(|v| v.env_slot.map(|s| (v.lila.clone(), s))).collect();
            pairs.sort_by_key(|(_, s)| *s);
            for (lila, slot) in pairs {
                if lila == "__par" || lila.is_empty() { continue; }
                fc.prelude.push(format!("__mem[int(__env + {})] = {};", flit(slot as f64), lila));
            }
        }
        let _ = lila_fn_name;
        Ok(fc)
    }

    fn new_block(&mut self) -> usize {
        let id = self.blocks.len();
        self.blocks.push(CBlock { stmts: Vec::new(), term: None });
        id
    }
    fn emit_stmt(&mut self, s: String) {
        if self.blocks[self.cur].term.is_some() {
            self.cur = self.new_block();
        }
        self.blocks[self.cur].stmts.push(s);
    }
    fn set_term(&mut self, t: CTerm) {
        if self.blocks[self.cur].term.is_some() {
            self.cur = self.new_block();
        }
        self.blocks[self.cur].term = Some(t);
    }
    fn jump(&mut self, target: usize) {
        self.set_term(CTerm::Goto(target));
    }
    fn branch(&mut self, cond: String, a: usize, b: usize) {
        self.set_term(CTerm::Branch(cond, a, b));
    }
    fn declare(&mut self, name: &str) -> String {
        if !self.decls.iter().any(|d| d == name) {
            self.decls.push(name.to_string());
        }
        name.to_string()
    }
    fn fresh_temp(&mut self) -> String {
        let n = self.pc.fresh_lila("t");
        self.declare(&n);
        n
    }

    fn cur_frame(&self) -> &ScopeFrame { self.scopes.last().unwrap() }

    fn env_slot_lval(env_expr: &str, slot: u32) -> String {
        format!("__mem[int({} + {})]", env_expr, flit(slot as f64))
    }

    fn resolve_var(&self, name: &str) -> Result<VarRef, String> {
        let cur_idx = self.scopes.len() - 1;
        for idx in (0..self.scopes.len()).rev() {
            if let Some(v) = self.scopes[idx].vars.get(name) {
                let depth = cur_idx - idx;
                if depth == 0 {
                    if self.scopes[cur_idx].has_env {
                        let slot = v.env_slot.ok_or_else(|| format!("front/general-ts: internal: env var '{}' has no slot", name))?;
                        return Ok(VarRef { lval: Self::env_slot_lval("__env", slot), ty: v.ty.clone() });
                    }
                    return Ok(VarRef { lval: v.lila.clone(), ty: v.ty.clone() });
                }
                // outer frame variable: walk the parent env chain
                let mut env_expr: String;
                if self.scopes[cur_idx].has_env {
                    env_expr = "__env".to_string();
                    for _ in 0..depth { env_expr = format!("__mem[int({})]", env_expr); }
                } else {
                    env_expr = "__par".to_string();
                    for _ in 1..depth { env_expr = format!("__mem[int({})]", env_expr); }
                }
                let slot = v.env_slot.ok_or_else(|| format!("front/general-ts: outer variable '{}' was not boxed (internal)", name))?;
                return Ok(VarRef { lval: Self::env_slot_lval(&env_expr, slot), ty: v.ty.clone() });
            }
        }
        if let Some(lila) = self.pc.global_lila.get(name) {
            let ty = self.pc.global_ty.get(name).cloned().unwrap_or(Ty::Unknown);
            return Ok(VarRef { lval: lila.clone(), ty });
        }
        Err(format!("front/general-ts: unknown identifier '{}'", name))
    }
}

fn scan_locals(
    stmts: &[Stmt],
    known: &mut HashMap<String, Ty>,
    globals: &HashMap<String, Ty>,
    classes: &HashMap<String, usize>,
    out: &mut Vec<(String, Ty, Option<String>)>,
) {
    let empty_methods: HashMap<String, Ty> = HashMap::new();
    for s in stmts {
        match s {
            Stmt::Let { name, ty, init } => {
                let mut t = ty_from_annotation(ty, classes);
                if t == Ty::Unknown {
                    if let Some(e) = init {
                        t = infer_expr_ty(e, known, globals, classes, &empty_methods);
                    }
                }
                if !out.iter().any(|(n, _, _)| n == name) {
                    out.push((name.clone(), t.clone(), ty.clone()));
                }
                if t != Ty::Unknown { known.insert(name.clone(), t); }
            }
            Stmt::Block(v) => scan_locals(v, known, globals, classes, out),
            Stmt::If { then_s, else_s, .. } => {
                scan_locals(then_s, known, globals, classes, out);
                scan_locals(else_s, known, globals, classes, out);
            }
            Stmt::While { body, .. } => scan_locals(body, known, globals, classes, out),
            Stmt::DoWhile { body, .. } => scan_locals(body, known, globals, classes, out),
            Stmt::For { init, body, .. } => {
                if let Some(i) = init { scan_locals(std::slice::from_ref(&**i), known, globals, classes, out); }
                scan_locals(body, known, globals, classes, out);
            }
            Stmt::ForOf { var, iter, body } => {
                let it = infer_expr_ty(iter, known, globals, classes, &empty_methods);
                let vt = match it { Ty::ObjArr(c) => Ty::Obj(c), _ => Ty::Num };
                if !out.iter().any(|(n, _, _)| n == var) { out.push((var.clone(), vt.clone(), None)); }
                known.insert(var.clone(), vt);
                scan_locals(body, known, globals, classes, out);
            }
            Stmt::ForIn { var, body, .. } => {
                if !out.iter().any(|(n, _, _)| n == var) { out.push((var.clone(), Ty::Num, None)); }
                known.insert(var.clone(), Ty::Num);
                scan_locals(body, known, globals, classes, out);
            }
            Stmt::Switch { items, .. } => {
                for it in items { scan_locals(&it.body, known, globals, classes, out); }
            }
            Stmt::Labeled(_, inner) => scan_locals(std::slice::from_ref(&**inner), known, globals, classes, out),
            Stmt::FuncDecl { name, .. } => {
                if !out.iter().any(|(n, _, _)| n == name) { out.push((name.clone(), Ty::Func, None)); }
                known.insert(name.clone(), Ty::Func);
            }
            _ => {}
        }
    }
}
fn refine_var_ty(specs: &mut Vec<(String, Ty, Option<String>)>, known: &mut HashMap<String, Ty>, name: &str, newty: Ty) {
    if let Some((_, old, ann)) = specs.iter_mut().find(|(n, _, _)| n == name) {
        if ann.is_none() {
            let take = match (&*old, &newty) {
                (Ty::Unknown, _) => true,
                (Ty::Num, Ty::Obj(_)) | (Ty::Num, Ty::ObjArr(_)) => true,
                (Ty::Arr, Ty::ObjArr(_)) => true,
                _ => false,
            };
            if take && *old != newty { *old = newty.clone(); }
        }
        known.insert(name.to_string(), old.clone());
    }
}

fn refine_expr_ty(e: &Expr, specs: &mut Vec<(String, Ty, Option<String>)>, known: &mut HashMap<String, Ty>,
                  globals: &HashMap<String, Ty>, classes: &HashMap<String, usize>) {
    let empty = HashMap::new();
    match e {
        Expr::Un(_, a) | Expr::Update(_, _, a) | Expr::Member(a, _) => refine_expr_ty(a, specs, known, globals, classes),
        Expr::Bin(_, a, b) | Expr::Assign(_, a, b) | Expr::Index(a, b) => {
            refine_expr_ty(a, specs, known, globals, classes);
            refine_expr_ty(b, specs, known, globals, classes);
        }
        Expr::Cond(a, b, c) => {
            refine_expr_ty(a, specs, known, globals, classes);
            refine_expr_ty(b, specs, known, globals, classes);
            refine_expr_ty(c, specs, known, globals, classes);
        }
        Expr::Call(callee, args) => {
            refine_expr_ty(callee, specs, known, globals, classes);
            for a in args { refine_expr_ty(a, specs, known, globals, classes); }
            if let Expr::Member(base, name) = &**callee {
                if name == "push" && args.len() == 1 {
                    if let Expr::Ident(arr) = &**base {
                        if matches!(known.get(arr), Some(Ty::Arr) | Some(Ty::Unknown) | None) {
                            let at = infer_expr_ty(&args[0], known, globals, classes, &empty);
                            if let Ty::Obj(cid) = at {
                                refine_var_ty(specs, known, arr, Ty::ObjArr(cid));
                            }
                        }
                    }
                }
            }
        }
        Expr::New { args, .. } => for a in args { refine_expr_ty(a, specs, known, globals, classes); },
        Expr::NewArray { len, .. } => refine_expr_ty(len, specs, known, globals, classes),
        Expr::ArrayLit(xs) => for x in xs { refine_expr_ty(x, specs, known, globals, classes); },
        _ => {}
    }
}

fn refine_stmt_ty(st: &Stmt, specs: &mut Vec<(String, Ty, Option<String>)>, known: &mut HashMap<String, Ty>,
                  globals: &HashMap<String, Ty>, classes: &HashMap<String, usize>) {
    let empty = HashMap::new();
    match st {
        Stmt::Let { name, init, .. } => {
            if let Some(e) = init {
                refine_expr_ty(e, specs, known, globals, classes);
                let t = infer_expr_ty(e, known, globals, classes, &empty);
                if t != Ty::Unknown { refine_var_ty(specs, known, name, t); }
            }
        }
        Stmt::Expr(e) | Stmt::Return(Some(e)) => refine_expr_ty(e, specs, known, globals, classes),
        Stmt::Block(v) => for x in v { refine_stmt_ty(x, specs, known, globals, classes); },
        Stmt::If { cond, then_s, else_s } => {
            refine_expr_ty(cond, specs, known, globals, classes);
            for x in then_s { refine_stmt_ty(x, specs, known, globals, classes); }
            for x in else_s { refine_stmt_ty(x, specs, known, globals, classes); }
        }
        Stmt::While { cond, body } => {
            refine_expr_ty(cond, specs, known, globals, classes);
            for x in body { refine_stmt_ty(x, specs, known, globals, classes); }
        }
        Stmt::DoWhile { body, cond } => {
            for x in body { refine_stmt_ty(x, specs, known, globals, classes); }
            refine_expr_ty(cond, specs, known, globals, classes);
        }
        Stmt::For { init, cond, step, body } => {
            if let Some(i) = init { refine_stmt_ty(i, specs, known, globals, classes); }
            if let Some(c) = cond { refine_expr_ty(c, specs, known, globals, classes); }
            if let Some(c) = step { refine_expr_ty(c, specs, known, globals, classes); }
            for x in body { refine_stmt_ty(x, specs, known, globals, classes); }
        }
        Stmt::ForOf { var, iter, body } => {
            refine_expr_ty(iter, specs, known, globals, classes);
            let it = infer_expr_ty(iter, known, globals, classes, &empty);
            if let Ty::ObjArr(c) = it { refine_var_ty(specs, known, var, Ty::Obj(c)); }
            for x in body { refine_stmt_ty(x, specs, known, globals, classes); }
        }
        Stmt::ForIn { iter, body, .. } => {
            refine_expr_ty(iter, specs, known, globals, classes);
            for x in body { refine_stmt_ty(x, specs, known, globals, classes); }
        }
        Stmt::Switch { disc, items } => {
            refine_expr_ty(disc, specs, known, globals, classes);
            for it in items {
                for l in &it.labels { refine_expr_ty(l, specs, known, globals, classes); }
                for x in &it.body { refine_stmt_ty(x, specs, known, globals, classes); }
            }
        }
        Stmt::Labeled(_, inner) => refine_stmt_ty(inner, specs, known, globals, classes),
        _ => {}
    }
}

fn refine_array_types(stmts: &[Stmt], specs: &mut Vec<(String, Ty, Option<String>)>, known: &mut HashMap<String, Ty>,
                      globals: &HashMap<String, Ty>, classes: &HashMap<String, usize>) {
    for _ in 0..8 {
        let before: Vec<(String, Ty)> = specs.iter().map(|(n, t, _)| (n.clone(), t.clone())).collect();
        for st in stmts { refine_stmt_ty(st, specs, known, globals, classes); }
        let after: Vec<(String, Ty)> = specs.iter().map(|(n, t, _)| (n.clone(), t.clone())).collect();
        if before == after { break; }
    }
}

#[derive(Clone)]
struct Val { code: String, ty: Ty, bool_expr: bool }

impl Val {
    fn num(code: String) -> Val { Val { code, ty: Ty::Num, bool_expr: false } }
    fn boolean(code: String) -> Val { Val { code, ty: Ty::Bool, bool_expr: true } }
}

enum LRef {
    Var { lval: String, ty: Ty },
    Field { addr: String, ty: Ty },
    Seq { kind: SeqKind, base: String, idx: String },
}

#[derive(Clone, Copy)]
enum SeqKind { Arr, F32, U16, U8 }

impl<'a> FunctionCompiler<'a> {
    fn as_f32(v: &Val) -> String {
        if v.bool_expr { format!("({} ? 1.0f : 0.0f)", v.code) } else { v.code.clone() }
    }
    fn as_cond(v: &Val) -> String {
        if v.bool_expr { format!("({})", v.code) } else { format!("({} != 0.0f)", Self::as_f32(v)) }
    }
    fn materialize(&mut self, v: &Val) -> String {
        let t = self.fresh_temp();
        let code = Self::as_f32(v);
        self.emit_stmt(format!("{} = {};", t, code));
        t
    }
    fn field_slot(&mut self, cid: usize, name: &str) -> Result<(usize, Ty), String> {
        for (i, s) in self.pc.layouts[cid].iter().enumerate() {
            if s.name == name {
                return Ok((1 + i, s.ty.clone()));
            }
        }
        Err(format!("front/general-ts: class '{}' has no field '{}'", self.pc.classes[cid].name, name))
    }
    fn seq_kind(&self, ty: &Ty) -> Option<SeqKind> {
        match ty {
            Ty::Arr | Ty::ObjArr(_) => Some(SeqKind::Arr),
            Ty::TArr(0) => Some(SeqKind::F32),
            Ty::TArr(1) => Some(SeqKind::U16),
            Ty::TArr(2) => Some(SeqKind::U8),
            _ => None,
        }
    }
    fn seq_store_helper(k: SeqKind) -> &'static str {
        match k {
            SeqKind::Arr => "__js_arr_set",
            SeqKind::F32 => "__js_ta_set_f32",
            SeqKind::U16 => "__js_ta_set_u16",
            SeqKind::U8 => "__js_ta_set_u8",
        }
    }

    fn resolve_lref(&mut self, target: &Expr) -> Result<LRef, String> {
        match target {
            Expr::Ident(name) => {
                let vr = self.resolve_var(name)?;
                Ok(LRef::Var { lval: vr.lval, ty: vr.ty })
            }
            Expr::Member(base, fname) => {
                let bv = self.lower_expr(base)?;
                let bt = self.materialize(&bv);
                let ty = bv.ty.clone();
                if let Ty::Obj(cid) = ty {
                    let (off, fty) = self.field_slot(cid, fname)?;
                    return Ok(LRef::Field { addr: format!("({} + {})", bt, flit(off as f64)), ty: fty });
                }
                // maybe a nested field access whose type inference is Unknown but class known is needed
                Err(format!("front/general-ts: member assignment '.{}' needs a class-typed object", fname))
            }
            Expr::Index(base, idx) => {
                let bv = self.lower_expr(base)?;
                let bt = self.materialize(&bv);
                let iv = self.lower_expr(idx)?;
                let it = self.materialize(&iv);
                let ty = bv.ty.clone();
                if let Some(kind) = self.seq_kind(&ty) {
                    return Ok(LRef::Seq { kind, base: bt, idx: it });
                }
                if let Ty::Obj(cid) = ty {
                    if let Expr::Ident(k) = &**idx {
                        if self.forin_key.as_deref() == Some(k.as_str()) {
                            if let Some(fname) = self.forin_field.clone() {
                                let (off, fty) = self.field_slot(cid, &fname)?;
                                return Ok(LRef::Field { addr: format!("({} + {})", bt, flit(off as f64)), ty: fty });
                            }
                        }
                    }
                }
                Err("front/general-ts: dynamic property indexing needs an array or typed array".to_string())
            }
            _ => Err("front/general-ts: invalid assignment target".to_string()),
        }
    }
    fn load_lref(&mut self, r: &LRef) -> Val {
        match r {
            LRef::Var { lval, ty } => Val { code: lval.clone(), ty: ty.clone(), bool_expr: false },
            LRef::Field { addr, ty } => Val { code: format!("__mem[int({})]", addr), ty: ty.clone(), bool_expr: false },
            LRef::Seq { kind, base, idx } => {
                let call = match kind {
                    SeqKind::Arr => format!("__js_arr_get({}, {})", base, idx),
                    _ => format!("__js_ta_get({}, {})", base, idx),
                };
                let t = self.fresh_temp();
                self.emit_stmt(format!("{} = {};", t, call));
                Val::num(t)
            }
        }
    }
    fn store_lref(&mut self, r: &LRef, v: &Val) -> Result<Val, String> {
        let vc = Self::as_f32(v);
        let val_t = self.materialize(&Val::num(vc));
        match r {
            LRef::Var { lval, ty } => {
                self.emit_stmt(format!("{} = {};", lval, val_t));
                Ok(Val { code: val_t, ty: ty.clone(), bool_expr: false })
            }
            LRef::Field { addr, ty } => {
                self.emit_stmt(format!("__mem[int({})] = {};", addr, val_t));
                Ok(Val { code: val_t, ty: ty.clone(), bool_expr: false })
            }
            LRef::Seq { kind, base, idx } => {
                let helper = Self::seq_store_helper(*kind);
                let rt = self.fresh_temp();
                self.emit_stmt(format!("{} = {}({}, {}, {});", rt, helper, base, idx, val_t));
                Ok(Val::num(rt))
            }
        }
    }
    fn combine_vals(op: AssignOp, a: &Val, b: &Val) -> Result<Val, String> {
        let x = Self::as_f32(a);
        let y = Self::as_f32(b);
        let expr = match op {
            AssignOp::Add => format!("({} + {})", x, y),
            AssignOp::Sub => format!("({} - {})", x, y),
            AssignOp::Mul => format!("({} * {})", x, y),
            AssignOp::Div => format!("({} / {})", x, y),
            AssignOp::Mod => format!("__js_mod({}, {})", x, y),
            AssignOp::And => format!("__js_and({}, {})", x, y),
            AssignOp::Or => format!("__js_or({}, {})", x, y),
            AssignOp::Xor => format!("__js_xor({}, {})", x, y),
            AssignOp::Shl => format!("__js_shl({}, {})", x, y),
            AssignOp::Shr => format!("__js_shr({}, {})", x, y),
            AssignOp::Set => return Err("internal: Set in combine_vals".to_string()),
        };
        Ok(Val::num(expr))
    }

    fn make_closure(&mut self, closure_id: u32, env_expr: &str) -> Result<Val, String> {
        let t = self.fresh_temp();
        self.emit_stmt(format!("{} = __js_alloc(2.0f);", t));
        self.emit_stmt(format!("__mem[int({})] = {};", t, flit((closure_id + 1) as f64)));
        self.emit_stmt(format!("__mem[int({} + 1.0f)] = {};", t, env_expr));
        Ok(Val { code: t, ty: Ty::Func, bool_expr: false })
    }

    fn compile_arrow_expr(&mut self, id: usize) -> Result<(), String> {
        if self.pc.arrow_compiled.contains(&id) { return Ok(()); }
        let meta = self.pc.arrow_meta.get(&id).cloned()
            .ok_or_else(|| "front/general-ts: internal: unknown arrow function".to_string())?;
        self.pc.arrow_compiled.insert(id);
        for e in self.pc.closure_entries.iter_mut() {
            if e.arrow_id == Some(id) { e.compiled = true; }
        }
        let text = self.pc.compile_closure_fn(&meta, self.scopes.clone(), self.method_class, self.in_ctor)?;
        self.pc.fn_texts.push(text);
        Ok(())
    }

    fn lower_expr(&mut self, e: &Expr) -> Result<Val, String> {
        match e {
            Expr::Num(v) => Ok(Val::num(flit(*v))),
            Expr::Bool(b) => Ok(Val::boolean(if *b { "true".to_string() } else { "false".to_string() })),
            Expr::Str(_) => Err("front/general-ts: E_TS_STRING_VALUE: unsupported TypeScript construct: string values (LILA has no strings)".to_string()),
            Expr::Template(_) => Err("front/general-ts: E_TS_TEMPLATE_LITERAL: unsupported TypeScript construct: template literals".to_string()),
            Expr::This => {
                let vr = self.resolve_var("this")?;
                Ok(Val { code: vr.lval, ty: vr.ty, bool_expr: false })
            }
            Expr::Super => Err("front/general-ts: 'super' is only valid in super(...) or super.method(...)".to_string()),
            Expr::Ident(name) => {
                if self.scopes.iter().rev().any(|s| s.vars.contains_key(name))
                    || self.pc.global_lila.contains_key(name) {
                    let vr = self.resolve_var(name)?;
                    return Ok(Val { code: vr.lval, ty: vr.ty, bool_expr: false });
                }
                if let Some(entry) = self.pc.closure_entries.iter().find(|e| e.top_name.as_deref() == Some(name.as_str())) {
                    let id = entry.id;
                    return self.make_closure(id, "0.0f");
                }
                if self.pc.top_fns.contains_key(name) {
                    return Err(format!("front/general-ts: system function '{}' cannot be used as a value", name));
                }
                Err(format!("front/general-ts: unknown identifier '{}'", name))
            }
            Expr::Un(op, a) => {
                let av = self.lower_expr(a)?;
                match op {
                    UnOp::Not => {
                        let c = Self::as_cond(&av);
                        Ok(Val::boolean(format!("(!({}))", c)))
                    }
                    UnOp::Neg => {
                        let x = Self::as_f32(&av);
                        Ok(Val::num(format!("(0.0f - {})", x)))
                    }
                    UnOp::Pos => Ok(Val::num(Self::as_f32(&av))),
                }
            }
            Expr::Bin(op, a, b) => {
                match op {
                    BinOp::LAnd | BinOp::LOr => {
                        let av = self.lower_expr(a)?;
                        let at = self.materialize(&av);
                        let cond = format!("({} != 0.0f)", at);
                        let rhs_bb = self.new_block();
                        let short_bb = self.new_block();
                        let merge_bb = self.new_block();
                        let res = self.fresh_temp();
                        if *op == BinOp::LAnd {
                            self.branch(cond, rhs_bb, short_bb);
                        } else {
                            self.branch(cond, short_bb, rhs_bb);
                        }
                        self.cur = short_bb;
                        if *op == BinOp::LAnd {
                            self.emit_stmt(format!("{} = 0.0f;", res));
                        } else {
                            self.emit_stmt(format!("{} = {};", res, at));
                        }
                        self.jump(merge_bb);
                        self.cur = rhs_bb;
                        let bv = self.lower_expr(b)?;
                        self.emit_stmt(format!("{} = {};", res, Self::as_f32(&bv)));
                        self.jump(merge_bb);
                        self.cur = merge_bb;
                        return Ok(Val::num(res));
                    }
                    BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => {
                        let av = self.lower_expr(a)?;
                        let bv = self.lower_expr(b)?;
                        let x = Self::as_f32(&av);
                        let y = Self::as_f32(&bv);
                        let tok = match op {
                            BinOp::Eq => "==", BinOp::Ne => "!=", BinOp::Lt => "<",
                            BinOp::Le => "<=", BinOp::Gt => ">", BinOp::Ge => ">=",
                            _ => unreachable!(),
                        };
                        return Ok(Val::boolean(format!("({} {} {})", x, tok, y)));
                    }
                    _ => {
                        let av = self.lower_expr(a)?;
                        let bv = self.lower_expr(b)?;
                        let x = Self::as_f32(&av);
                        let y = Self::as_f32(&bv);
                        let code = match op {
                            BinOp::Add => format!("({} + {})", x, y),
                            BinOp::Sub => format!("({} - {})", x, y),
                            BinOp::Mul => format!("({} * {})", x, y),
                            BinOp::Div => format!("({} / {})", x, y),
                            BinOp::Mod => format!("__js_mod({}, {})", x, y),
                            BinOp::BitAnd => format!("__js_and({}, {})", x, y),
                            BinOp::BitOr => format!("__js_or({}, {})", x, y),
                            BinOp::BitXor => format!("__js_xor({}, {})", x, y),
                            BinOp::Shl => format!("__js_shl({}, {})", x, y),
                            BinOp::Shr => format!("__js_shr({}, {})", x, y),
                            _ => unreachable!(),
                        };
                        return Ok(Val::num(code));
                    }
                }
            }
            Expr::Cond(c, a, b) => {
                let cv = self.lower_expr(c)?;
                let cond = Self::as_cond(&cv);
                let then_bb = self.new_block();
                let else_bb = self.new_block();
                let merge_bb = self.new_block();
                let res = self.fresh_temp();
                self.branch(cond, then_bb, else_bb);
                self.cur = then_bb;
                let av = self.lower_expr(a)?;
                self.emit_stmt(format!("{} = {};", res, Self::as_f32(&av)));
                self.jump(merge_bb);
                self.cur = else_bb;
                let bv = self.lower_expr(b)?;
                self.emit_stmt(format!("{} = {};", res, Self::as_f32(&bv)));
                self.jump(merge_bb);
                self.cur = merge_bb;
                Ok(Val::num(res))
            }
            Expr::Assign(op, target, rhs) => {
                let r = self.resolve_lref(target)?;
                let new_val = if *op == AssignOp::Set {
                    self.lower_expr(rhs)?
                } else {
                    let old = self.load_lref(&r);
                    let rv = self.lower_expr(rhs)?;
                    Self::combine_vals(*op, &old, &rv)?
                };
                self.store_lref(&r, &new_val)
            }
            Expr::Update(op, prefix, target) => {
                let r = self.resolve_lref(target)?;
                let old = self.load_lref(&r);
                let old_t = self.materialize(&old);
                let one = Val::num("1.0f".to_string());
                let new_expr = match op {
                    IncDec::Inc => format!("({} + 1.0f)", old_t),
                    IncDec::Dec => format!("({} - 1.0f)", old_t),
                };
                let _ = one;
                let stored = self.store_lref(&r, &Val::num(new_expr))?;
                if *prefix { Ok(stored) } else { Ok(Val::num(old_t)) }
            }
            Expr::Member(base, name) => {
                if let Expr::Ident(m) = &**base {
                    if m == "Math" {
                        if name == "PI" { return Ok(Val::num(flit(std::f64::consts::PI))); }
                        return Err(format!("front/general-ts: E_TS_MATH: unsupported TypeScript construct: Math.{}", name));
                    }
                }
                let bv = self.lower_expr(base)?;
                let ty = bv.ty.clone();
                if name == "length" && matches!(ty, Ty::Arr | Ty::ObjArr(_) | Ty::TArr(_)) {
                    let bt = Self::as_f32(&bv);
                    let t = self.fresh_temp();
                    self.emit_stmt(format!("{} = __js_len({});", t, bt));
                    return Ok(Val::num(t));
                }
                if let Ty::Obj(cid) = ty {
                    let (off, fty) = self.field_slot(cid, name)?;
                    let bt = Self::as_f32(&bv);
                    return Ok(Val { code: format!("__mem[int(({}) + {})]", bt, flit(off as f64)), ty: fty, bool_expr: false });
                }
                Err(format!("front/general-ts: member '.{}' on non-object value", name))
            }
            Expr::Index(base, idx) => {
                let bv = self.lower_expr(base)?;
                let ty = bv.ty.clone();
                if let Ty::Obj(cid) = ty {
                    if let Expr::Ident(k) = &**idx {
                        if self.forin_key.as_deref() == Some(k.as_str()) {
                            if let Some(fname) = self.forin_field.clone() {
                                let (off, fty) = self.field_slot(cid, &fname)?;
                                let bt = Self::as_f32(&bv);
                                return Ok(Val { code: format!("__mem[int(({}) + {})]", bt, flit(off as f64)), ty: fty, bool_expr: false });
                            }
                        }
                    }
                    return Err("front/general-ts: dynamic property indexing needs an array or typed array".to_string());
                }
                let kind = self.seq_kind(&ty)
                    .ok_or_else(|| "front/general-ts: indexing needs an array or typed array".to_string())?;
                let iv = self.lower_expr(idx)?;
                let bt = Self::as_f32(&bv);
                let it = Self::as_f32(&iv);
                let call = match kind {
                    SeqKind::Arr => format!("__js_arr_get({}, {})", bt, it),
                    _ => format!("__js_ta_get({}, {})", bt, it),
                };
                let t = self.fresh_temp();
                self.emit_stmt(format!("{} = {};", t, call));
                let rty = if let Ty::ObjArr(cid) = ty { Ty::Obj(cid) } else { Ty::Num };
                Ok(Val { code: t, ty: rty, bool_expr: false })
            }
            Expr::ArrayLit(elems) => {
                let cap = (elems.len() as f64).max(4.0);
                let h = self.fresh_temp();
                self.emit_stmt(format!("{} = __js_seq_new({});", h, flit(cap)));
                for el in elems {
                    let ev = self.lower_expr(el)?;
                    let t = self.fresh_temp();
                    self.emit_stmt(format!("{} = __js_arr_push({}, {});", t, h, Self::as_f32(&ev)));
                }
                Ok(Val { code: h, ty: Ty::Arr, bool_expr: false })
            }
            Expr::NewArray { elem, len } => {
                let lv = self.lower_expr(len)?;
                let call = format!("__js_ta_new({})", Self::as_f32(&lv));
                let h = self.fresh_temp();
                self.emit_stmt(format!("{} = {};", h, call));
                let k = match elem { ArrKind::Float32 => 0, ArrKind::Uint16 => 1, ArrKind::Uint8 => 2 };
                Ok(Val { code: h, ty: Ty::TArr(k), bool_expr: false })
            }
            Expr::New { class, args } => self.lower_new(class, args),
            Expr::Call(callee, args) => self.lower_call(callee, args),
            Expr::Func { id, .. } => {
                let meta = self.pc.arrow_meta.get(id).cloned()
                    .ok_or_else(|| "front/general-ts: internal: arrow metadata missing".to_string())?;
                self.compile_arrow_expr(*id)?;
                let cur = self.scopes.last().unwrap();
                let env_expr = if cur.has_env { "__env".to_string() } else { "0.0f".to_string() };
                self.make_closure(meta.closure_id, &env_expr)
            }
        }
    }
}

impl<'a> FunctionCompiler<'a> {
    fn lower_args(&mut self, args: &[Expr]) -> Result<Vec<String>, String> {
        let mut out = Vec::new();
        for a in args {
            let v = self.lower_expr(a)?;
            let t = self.materialize(&v);
            out.push(t);
        }
        Ok(out)
    }

    fn lower_new(&mut self, class: &str, args: &[Expr]) -> Result<Val, String> {
        if class == "__Array" {
            if args.len() != 1 {
                return Err("front/general-ts: Array constructor expects one length argument".to_string());
            }
            let lv = self.lower_expr(&args[0])?;
            let l = Self::as_f32(&lv);
            let h = self.fresh_temp();
            self.emit_stmt(format!("{} = __js_array_len_new({});", h, l));
            return Ok(Val { code: h, ty: Ty::Arr, bool_expr: false });
        }
        let cid = *self.pc.class_by_name.get(class)
            .ok_or_else(|| format!("front/general-ts: new of unknown class '{}'", class))?;
        let arg_codes = self.lower_args(args)?;
        let slots = self.pc.layouts[cid].clone();
        let total = 1 + slots.len();
        let h = self.fresh_temp();
        self.emit_stmt(format!("{} = __js_alloc({});", h, flit(total as f64)));
        self.emit_stmt(format!("__mem[int({})] = {};", h, flit((cid + 1) as f64)));
        for (i, slot) in slots.iter().enumerate() {
            if let Some(def) = &slot.default {
                let dv = self.lower_expr(def)?;
                let dc = Self::as_f32(&dv);
                self.emit_stmt(format!("__mem[int(({}) + {})] = {};", h, flit((1 + i) as f64), dc));
            }
        }
        // constructor: own ctor, else implicit forwarding to nearest base ctor
        let own_ctor = self.pc.classes[cid].ctor.clone();
        if let Some(ct) = own_ctor {
            if arg_codes.len() != ct.params.len() {
                return Err(format!("front/general-ts: constructor of '{}' expects {} args, got {}", class, ct.params.len(), arg_codes.len()));
            }
            let cname = self.pc.ctor_lila_name(cid);
            let mut all = vec![h.clone()];
            all.extend(arg_codes.iter().cloned());
            let t = self.fresh_temp();
            self.emit_stmt(format!("{} = {}({});", t, cname, all.join(", ")));
        } else {
            // find nearest ancestor with a constructor
            let mut b = self.pc.classes[cid].base;
            let mut found = None;
            while let Some(bc) = b {
                if let Some(ct) = &self.pc.classes[bc].ctor { found = Some((bc, ct.clone())); break; }
                b = self.pc.classes[bc].base;
            }
            if let Some((bc, ct)) = found {
                if arg_codes.len() != ct.params.len() {
                    return Err(format!("front/general-ts: implicit constructor of '{}' forwards {} args, base '{}' expects {}", class, arg_codes.len(), self.pc.classes[bc].name, ct.params.len()));
                }
                let cname = self.pc.ctor_lila_name(bc);
                let mut all = vec![h.clone()];
                all.extend(arg_codes.iter().cloned());
                let t = self.fresh_temp();
                self.emit_stmt(format!("{} = {}({});", t, cname, all.join(", ")));
            } else if !arg_codes.is_empty() {
                return Err(format!("front/general-ts: class '{}' has no constructor for {} args", class, arg_codes.len()));
            }
        }
        Ok(Val { code: h, ty: Ty::Obj(cid), bool_expr: false })
    }

    fn lower_call(&mut self, callee: &Expr, args: &[Expr]) -> Result<Val, String> {
        // super(...) / super.method(...)
        if matches!(callee, Expr::Super) {
            if !self.in_ctor { return Err("front/general-ts: super(...) is only valid in a constructor".to_string()); }
            let cid = self.method_class.ok_or_else(|| "front/general-ts: super(...) outside a class".to_string())?;
            let parent = self.pc.classes[cid].base.ok_or_else(|| "front/general-ts: super(...) in a class with no base".to_string())?;
            let arg_codes = self.lower_args(args)?;
            let this = self.resolve_var("this")?.lval;
            let mut b = Some(parent);
            let mut target = None;
            while let Some(bc) = b {
                if let Some(ct) = &self.pc.classes[bc].ctor { target = Some((bc, ct.clone())); break; }
                b = self.pc.classes[bc].base;
            }
            let Some((bc, ct)) = target else {
                if arg_codes.is_empty() { return Ok(Val::num("0.0f".to_string())); }
                return Err("front/general-ts: base constructor has no parameters to forward".to_string());
            };
            if arg_codes.len() != ct.params.len() {
                return Err(format!("front/general-ts: super(...) expects {} args, got {}", ct.params.len(), arg_codes.len()));
            }
            let cname = self.pc.ctor_lila_name(bc);
            let mut all = vec![this];
            all.extend(arg_codes);
            let t = self.fresh_temp();
            self.emit_stmt(format!("{} = {}({});", t, cname, all.join(", ")));
            return Ok(Val::num(t));
        }
        if let Expr::Member(base, name) = callee {
            if matches!(&**base, Expr::Super) {
                if !self.in_ctor && self.method_class.is_none() {
                    return Err("front/general-ts: super.method(...) outside a class".to_string());
                }
                let cid = self.method_class.ok_or_else(|| "front/general-ts: super.method(...) outside a class".to_string())?;
                let parent = self.pc.classes[cid].base.ok_or_else(|| "front/general-ts: super.method(...) in a class with no base".to_string())?;
                let (owner, decl) = self.pc.resolve_method(parent, name)
                    .ok_or_else(|| format!("front/general-ts: base class has no method '{}'", name))?;
                if args.len() != decl.params.len() {
                    return Err(format!("front/general-ts: super.{} expects {} args, got {}", name, decl.params.len(), args.len()));
                }
                let this = self.resolve_var("this")?.lval;
                let arg_codes = self.lower_args(args)?;
                let call = self.pc.method_lila_name(owner, name);
                let mut all = vec![this];
                all.extend(arg_codes);
                let t = self.fresh_temp();
                self.emit_stmt(format!("{} = {}({});", t, call, all.join(", ")));
                return Ok(Val::num(t));
            }
            if let Expr::Ident(base_name) = &**base {
                if base_name == "Math" {
                    let vals: Vec<String> = self.lower_args(args)?;
                    let code = match name.as_str() {
                        "abs" if vals.len() == 1 => format!("__js_abs({})", vals[0]),
                        "floor" if vals.len() == 1 => format!("__js_floor({})", vals[0]),
                        "ceil" if vals.len() == 1 => format!("__js_ceil({})", vals[0]),
                        "round" if vals.len() == 1 => format!("__js_round({})", vals[0]),
                        "min" if vals.len() == 2 => format!("__js_min({}, {})", vals[0], vals[1]),
                        "max" if vals.len() == 2 => format!("__js_max({}, {})", vals[0], vals[1]),
                        "sqrt" if vals.len() == 1 => format!("fsqrt({})", vals[0]),
                        "trunc" if vals.len() == 1 => format!("__js_trunc({})", vals[0]),
                        _ => return Err(format!("front/general-ts: E_TS_MATH: unsupported TypeScript construct: Math.{}", name)),
                    };
                    let t = self.fresh_temp();
                    self.emit_stmt(format!("{} = {};", t, code));
                    return Ok(Val::num(t));
                }
                if base_name == "console" {
                    return Ok(Val::num("0.0f".to_string()));
                }
                if base_name == "Lila" {
                    return Err("front/general-ts: Lila runtime calls are not supported inside general TS function bodies".to_string());
                }
            }
            let bv = self.lower_expr(base)?;
            let bty = bv.ty.clone();
            if matches!(bty, Ty::Arr | Ty::ObjArr(_)) && (name == "push" || name == "pop") {
                let bt = self.materialize(&bv);
                if name == "push" {
                    if args.len() != 1 { return Err("front/general-ts: Array.push expects one argument".to_string()); }
                    let av = self.lower_expr(&args[0])?;
                    let ac = Self::as_f32(&av);
                    let t = self.fresh_temp();
                    self.emit_stmt(format!("{} = __js_arr_push({}, {});", t, bt, ac));
                    return Ok(Val::num(t));
                } else {
                    if !args.is_empty() { return Err("front/general-ts: Array.pop expects no arguments".to_string()); }
                    let t = self.fresh_temp();
                    self.emit_stmt(format!("{} = __js_arr_pop({});", t, bt));
                    let rty = if let Ty::ObjArr(cid) = bty { Ty::Obj(cid) } else { Ty::Num };
                    return Ok(Val { code: t, ty: rty, bool_expr: false });
                }
            }
            let Ty::Obj(cid) = bty else {
                return Err(format!("front/general-ts: method '.{}' on non-object value", name));
            };
            let (owner, decl) = self.pc.resolve_method(cid, name)
                .ok_or_else(|| format!("front/general-ts: no method '{}' on class '{}'", name, self.pc.classes[cid].name))?;
            if args.len() != decl.params.len() {
                return Err(format!("front/general-ts: method '{}.{}' expects {} args, got {}", self.pc.classes[cid].name, name, decl.params.len(), args.len()));
            }
            let this_t = self.materialize(&bv);
            let arg_codes = self.lower_args(args)?;
            let call = if let Some((_c, lname)) = self.pc.direct_methods.get(&(cid, name.clone())) {
                lname.clone()
            } else {
                // direct to resolved owner as a fallback
                self.pc.method_lila_name(owner, name)
            };
            let mut all = vec![this_t];
            all.extend(arg_codes);
            let t = self.fresh_temp();
            self.emit_stmt(format!("{} = {}({});", t, call, all.join(", ")));
            return Ok(Val::num(t));
        }
        // callee Ident / arbitrary expression
        if let Expr::Ident(name) = callee {
            if name == "Number" {
                if args.len() != 1 { return Err("front/general-ts: Number() expects one argument".to_string()); }
                let v = self.lower_expr(&args[0])?;
                return Ok(Val::num(Self::as_f32(&v)));
            }
            if name == "Boolean" {
                if args.len() != 1 { return Err("front/general-ts: Boolean() expects one argument".to_string()); }
                let v = self.lower_expr(&args[0])?;
                let c = Self::as_cond(&v);
                return Ok(Val::boolean(c));
            }
            if name == "parseInt" || name == "parseFloat" {
                if args.is_empty() { return Err(format!("front/general-ts: {}() expects an argument", name)); }
                let v = self.lower_expr(&args[0])?;
                let x = Self::as_f32(&v);
                let t = self.fresh_temp();
                if name == "parseInt" {
                    self.emit_stmt(format!("{} = __js_trunc({});", t, x));
                } else {
                    self.emit_stmt(format!("{} = {};", t, x));
                }
                return Ok(Val::num(t));
            }
            let shadowed = self.scopes.iter().rev().any(|s| s.vars.contains_key(name))
                || self.pc.global_lila.contains_key(name);
            if !shadowed {
                if let Some(info) = self.pc.top_fns.get(name).cloned() {
                    if info.is_system {
                        return Err(format!("front/general-ts: system function '{}' cannot be called in an expression", name));
                    }
                    if args.len() != info.params.len() {
                        return Err(format!("front/general-ts: function '{}' expects {} args, got {}", name, info.params.len(), args.len()));
                    }
                    let arg_codes = self.lower_args(args)?;
                    let t = self.fresh_temp();
                    self.emit_stmt(format!("{} = {}({});", t, info.lila_name, arg_codes.join(", ")));
                    return Ok(Val::num(t));
                }
            }
            let cv = self.lower_expr(callee)?;
            return self.indirect_call(cv, args);
        }
        let cv = self.lower_expr(callee)?;
        self.indirect_call(cv, args)
    }

    fn indirect_call(&mut self, callee: Val, args: &[Expr]) -> Result<Val, String> {
        let ct = self.materialize(&callee);
        let arg_codes = self.lower_args(args)?;
        let arity = arg_codes.len();
        self.pc.arity_helpers_needed.insert(arity);
        let mut all = vec![ct];
        all.extend(arg_codes);
        let t = self.fresh_temp();
        self.emit_stmt(format!("{} = __calld{}({});", t, arity, all.join(", ")));
        Ok(Val::num(t))
    }
}
impl<'a> FunctionCompiler<'a> {
    fn compile_stmts(&mut self, stmts: &[Stmt]) -> Result<(), String> {
        if !self.hoist_done {
            self.hoist_done = true;
            for s in stmts {
                if let Stmt::FuncDecl { id, .. } = s {
                    self.hoisted.insert(*id);
                    self.compile_stmt(s, None)?;
                }
            }
        }
        for s in stmts {
            if let Stmt::FuncDecl { id, .. } = s {
                if self.hoisted.contains(id) { continue; }
            }
            if self.blocks[self.cur].term.is_some() {
                self.cur = self.new_block();
            }
            self.compile_stmt(s, None)?;
        }
        Ok(())
    }

    fn find_break(&self, label: &Option<String>) -> Result<usize, String> {
        if let Some(lab) = label {
            if let Some(c) = self.ctrl.iter().rev().find(|c| c.label.as_deref() == Some(lab.as_str())) {
                return Ok(c.break_bb);
            }
            return Err(format!("front/general-ts: break '{}' has no enclosing labeled statement", lab));
        }
        self.ctrl.last().map(|c| c.break_bb)
            .ok_or_else(|| "front/general-ts: break outside loop or switch".to_string())
    }
    fn find_continue(&self, label: &Option<String>) -> Result<usize, String> {
        if let Some(lab) = label {
            if let Some(c) = self.ctrl.iter().rev().find(|c| c.label.as_deref() == Some(lab.as_str()) && c.continue_bb.is_some()) {
                return Ok(c.continue_bb.unwrap());
            }
            return Err(format!("front/general-ts: continue '{}' has no enclosing labeled loop", lab));
        }
        for c in self.ctrl.iter().rev() {
            if let Some(t) = c.continue_bb { return Ok(t); }
        }
        Err("front/general-ts: continue outside loop".to_string())
    }

    fn compile_stmt(&mut self, s: &Stmt, label: Option<&str>) -> Result<(), String> {
        match s {
            Stmt::Empty => Ok(()),
            Stmt::Labeled(name, inner) => self.compile_stmt(inner, Some(name.as_str())),
            Stmt::Block(v) => {
                if let Some(lab) = label {
                    let end = self.new_block();
                    self.ctrl.push(Ctrl { label: Some(lab.to_string()), break_bb: end, continue_bb: None });
                    self.compile_stmts(v)?;
                    if self.blocks[self.cur].term.is_none() { self.jump(end); }
                    self.ctrl.pop();
                    self.cur = end;
                } else {
                    self.compile_stmts(v)?;
                }
                Ok(())
            }
            Stmt::Let { name, init, .. } => {
                let vr = self.resolve_var(name)?;
                let v = match init {
                    Some(e) => self.lower_expr(e)?,
                    None => Val::num("0.0f".to_string()),
                };
                let r = LRef::Var { lval: vr.lval, ty: vr.ty };
                self.store_lref(&r, &v)?;
                Ok(())
            }
            Stmt::Expr(e) => { let _ = self.lower_expr(e)?; Ok(()) }
            Stmt::If { cond, then_s, else_s } => {
                let cv = self.lower_expr(cond)?;
                let cond_s = Self::as_cond(&cv);
                let then_b = self.new_block();
                let else_b = self.new_block();
                let merge_b = self.new_block();
                self.branch(cond_s, then_b, else_b);
                self.cur = then_b;
                self.compile_stmts(then_s)?;
                if self.blocks[self.cur].term.is_none() { self.jump(merge_b); }
                self.cur = else_b;
                self.compile_stmts(else_s)?;
                if self.blocks[self.cur].term.is_none() { self.jump(merge_b); }
                self.cur = merge_b;
                Ok(())
            }
            Stmt::While { cond, body } => {
                let cond_b = self.new_block();
                let body_b = self.new_block();
                let exit_b = self.new_block();
                self.jump(cond_b);
                self.cur = cond_b;
                let cv = self.lower_expr(cond)?;
                let cs = Self::as_cond(&cv);
                self.branch(cs, body_b, exit_b);
                self.ctrl.push(Ctrl { label: label.map(|x| x.to_string()), break_bb: exit_b, continue_bb: Some(cond_b) });
                self.cur = body_b;
                self.compile_stmts(body)?;
                if self.blocks[self.cur].term.is_none() { self.jump(cond_b); }
                self.ctrl.pop();
                self.cur = exit_b;
                Ok(())
            }
            Stmt::DoWhile { body, cond } => {
                let body_b = self.new_block();
                let cond_b = self.new_block();
                let exit_b = self.new_block();
                self.jump(body_b);
                self.ctrl.push(Ctrl { label: label.map(|x| x.to_string()), break_bb: exit_b, continue_bb: Some(cond_b) });
                self.cur = body_b;
                self.compile_stmts(body)?;
                if self.blocks[self.cur].term.is_none() { self.jump(cond_b); }
                self.ctrl.pop();
                self.cur = cond_b;
                let cv = self.lower_expr(cond)?;
                let cs = Self::as_cond(&cv);
                self.branch(cs, body_b, exit_b);
                self.cur = exit_b;
                Ok(())
            }
            Stmt::For { init, cond, step, body } => {
                if let Some(i) = init { self.compile_stmt(i, None)?; }
                let cond_b = self.new_block();
                let body_b = self.new_block();
                let step_b = self.new_block();
                let exit_b = self.new_block();
                self.jump(cond_b);
                self.cur = cond_b;
                let cs = if let Some(c) = cond {
                    let cv = self.lower_expr(c)?;
                    Self::as_cond(&cv)
                } else { "true".to_string() };
                self.branch(cs, body_b, exit_b);
                self.ctrl.push(Ctrl { label: label.map(|x| x.to_string()), break_bb: exit_b, continue_bb: Some(step_b) });
                self.cur = body_b;
                self.compile_stmts(body)?;
                if self.blocks[self.cur].term.is_none() { self.jump(step_b); }
                self.ctrl.pop();
                self.cur = step_b;
                if let Some(st) = step {
                    // update expression is evaluated as an expression statement
                    self.compile_stmt(&Stmt::Expr(st.clone()), None)?;
                }
                self.jump(cond_b);
                self.cur = exit_b;
                Ok(())
            }
            Stmt::ForOf { var, iter, body } => self.compile_for_of(var, iter, body, label, false),
            Stmt::ForIn { var, iter, body } => self.compile_for_in(var, iter, body, label),
            Stmt::Switch { disc, items } => self.compile_switch(disc, items, label),
            Stmt::Break(lab) => {
                let t = self.find_break(lab)?;
                self.jump(t);
                Ok(())
            }
            Stmt::Continue(lab) => {
                let t = self.find_continue(lab)?;
                self.jump(t);
                Ok(())
            }
            Stmt::Return(opt) => {
                if self.is_void {
                    if let Some(e) = opt { let _ = self.lower_expr(e)?; }
                    self.set_term(CTerm::Return(None));
                } else {
                    let v = match opt {
                        Some(e) => Self::as_f32(&self.lower_expr(e)?),
                        None => "0.0f".to_string(),
                    };
                    self.set_term(CTerm::Return(Some(v)));
                }
                Ok(())
            }
            Stmt::FuncDecl { id, name, .. } => {
                let meta = self.pc.arrow_meta.get(id).cloned()
                    .ok_or_else(|| "front/general-ts: internal: nested function metadata missing".to_string())?;
                self.compile_arrow_expr(*id)?;
                let cur = self.scopes.last().unwrap();
                let env_expr = if cur.has_env { "__env".to_string() } else { "0.0f".to_string() };
                let cv = self.make_closure(meta.closure_id, &env_expr)?;
                let vr = self.resolve_var(name)?;
                let r = LRef::Var { lval: vr.lval, ty: vr.ty };
                self.store_lref(&r, &cv)?;
                Ok(())
            }
        }
    }

    fn compile_for_of(&mut self, var: &str, iter: &Expr, body: &[Stmt], label: Option<&str>, assign_index: bool) -> Result<(), String> {
        let iv = self.lower_expr(iter)?;
        if matches!(iv.ty, Ty::Obj(_)) {
            return Err("front/general-ts: for-of over a class instance needs an array or typed array (no iterator)".to_string());
        }
        let h = self.materialize(&iv);
        let kind = self.seq_kind(&iv.ty);
        let idx = self.fresh_temp();
        self.emit_stmt(format!("{} = 0.0f;", idx));
        let cond_b = self.new_block();
        let body_b = self.new_block();
        let step_b = self.new_block();
        let exit_b = self.new_block();
        self.jump(cond_b);
        self.cur = cond_b;
        let cond = format!("({} < __js_len({}))", idx, h);
        self.branch(cond, body_b, exit_b);
        self.ctrl.push(Ctrl { label: label.map(|x| x.to_string()), break_bb: exit_b, continue_bb: Some(step_b) });
        self.cur = body_b;
        let vr = self.resolve_var(var)?;
        let val_t = self.fresh_temp();
        if assign_index {
            self.emit_stmt(format!("{} = {};", val_t, idx));
        } else {
            let call = match kind {
                Some(SeqKind::Arr) | None => format!("__js_arr_get({}, {})", h, idx),
                _ => format!("__js_ta_get({}, {})", h, idx),
            };
            self.emit_stmt(format!("{} = {};", val_t, call));
        }
        let r = LRef::Var { lval: vr.lval, ty: vr.ty };
        self.store_lref(&r, &Val::num(val_t))?;
        self.compile_stmts(body)?;
        if self.blocks[self.cur].term.is_none() { self.jump(step_b); }
        self.ctrl.pop();
        self.cur = step_b;
        self.emit_stmt(format!("{} = ({} + 1.0f);", idx, idx));
        self.jump(cond_b);
        self.cur = exit_b;
        Ok(())
    }

    fn compile_for_in(&mut self, var: &str, iter: &Expr, body: &[Stmt], label: Option<&str>) -> Result<(), String> {
        let iv = self.lower_expr(iter)?;
        if let Ty::Obj(cid) = iv.ty {
            let obj_t = self.materialize(&iv);
            let fields: Vec<String> = self.pc.layouts[cid].iter().map(|s| s.name.clone()).collect();
            let exit_b = self.new_block();
            let mut field_blocks: Vec<usize> = Vec::new();
            for _ in &fields { field_blocks.push(self.new_block()); }
            if fields.is_empty() {
                self.jump(exit_b);
                self.cur = exit_b;
                return Ok(());
            }
            self.jump(field_blocks[0]);
            for (i, fname) in fields.iter().enumerate() {
                self.cur = field_blocks[i];
                let vr = self.resolve_var(var)?;
                let r = LRef::Var { lval: vr.lval, ty: vr.ty };
                self.store_lref(&r, &Val::num(flit(i as f64)))?;
                let next_bb = if i + 1 < fields.len() { field_blocks[i + 1] } else { exit_b };
                self.ctrl.push(Ctrl { label: label.map(|x| x.to_string()), break_bb: exit_b, continue_bb: Some(next_bb) });
                let prev_key = self.forin_key.clone();
                let prev_field = self.forin_field.clone();
                self.forin_key = Some(var.to_string());
                self.forin_field = Some(fname.clone());
                self.emit_stmt(format!("// for-in field {} of {}", fname, self.pc.classes[cid].name));
                self.compile_stmts(body)?;
                self.forin_key = prev_key;
                self.forin_field = prev_field;
                if self.blocks[self.cur].term.is_none() { self.jump(next_bb); }
                self.ctrl.pop();
            }
            let _ = obj_t;
            self.cur = exit_b;
            return Ok(());
        }
        // array / typed array: iterate indices
        let h = self.materialize(&iv);
        let idx = self.fresh_temp();
        self.emit_stmt(format!("{} = 0.0f;", idx));
        let cond_b = self.new_block();
        let body_b = self.new_block();
        let step_b = self.new_block();
        let exit_b = self.new_block();
        self.jump(cond_b);
        self.cur = cond_b;
        let cond = format!("({} < __js_len({}))", idx, h);
        self.branch(cond, body_b, exit_b);
        self.ctrl.push(Ctrl { label: label.map(|x| x.to_string()), break_bb: exit_b, continue_bb: Some(step_b) });
        self.cur = body_b;
        let vr = self.resolve_var(var)?;
        let r = LRef::Var { lval: vr.lval, ty: vr.ty };
        self.store_lref(&r, &Val::num(idx.clone()))?;
        self.compile_stmts(body)?;
        if self.blocks[self.cur].term.is_none() { self.jump(step_b); }
        self.ctrl.pop();
        self.cur = step_b;
        self.emit_stmt(format!("{} = ({} + 1.0f);", idx, idx));
        self.jump(cond_b);
        self.cur = exit_b;
        Ok(())
    }

    fn compile_switch(&mut self, disc: &Expr, items: &[SwitchItem], label: Option<&str>) -> Result<(), String> {
        let dv = self.lower_expr(disc)?;
        let dt = self.materialize(&dv);
        let exit_b = self.new_block();
        let mut case_blocks: Vec<usize> = Vec::new();
        for _ in items { case_blocks.push(self.new_block()); }
        let default_idx = items.iter().position(|it| it.labels.is_empty());
        let default_target = default_idx.map(|i| case_blocks[i]).unwrap_or(exit_b);
        let labeled: Vec<usize> = items.iter().enumerate().filter(|(_, it)| !it.labels.is_empty()).map(|(i, _)| i).collect();
        if labeled.is_empty() {
            self.jump(default_target);
        } else {
            let first_check = self.cur;
            let mut checks: Vec<usize> = vec![first_check];
            for _ in 1..labeled.len() { checks.push(self.new_block()); }
            for (k, &idx) in labeled.iter().enumerate() {
                self.cur = checks[k];
                let mut conds: Vec<String> = Vec::new();
                for lab in &items[idx].labels {
                    let lv = self.lower_expr(lab)?;
                    conds.push(format!("({} == {})", dt, Self::as_f32(&lv)));
                }
                let cond = if conds.len() == 1 { conds[0].clone() } else {
                    format!("({})", conds.iter().map(|c| format!("({})", c)).collect::<Vec<_>>().join(" || "))
                };
                let next = if k + 1 < labeled.len() { checks[k + 1] } else { default_target };
                self.branch(cond, case_blocks[idx], next);
            }
        }
        self.ctrl.push(Ctrl { label: label.map(|x| x.to_string()), break_bb: exit_b, continue_bb: None });
        for (i, item) in items.iter().enumerate() {
            self.cur = case_blocks[i];
            self.compile_stmts(&item.body)?;
            if self.blocks[self.cur].term.is_none() {
                let next = if i + 1 < items.len() { case_blocks[i + 1] } else { exit_b };
                self.jump(next);
            }
        }
        self.ctrl.pop();
        self.cur = exit_b;
        Ok(())
    }

    fn finish_text(mut self, lila_name: &str) -> Result<String, String> {
        if self.blocks[self.cur].term.is_none() {
            if self.is_void {
                self.blocks[self.cur].term = Some(CTerm::Return(None));
            } else {
                self.blocks[self.cur].term = Some(CTerm::Return(Some("0.0f".to_string())));
            }
        }
        let mut out = String::new();
        let mut sig = String::new();
        for (i, (pn, _ty)) in self.lila_params.iter().enumerate() {
            if i > 0 { sig.push_str(", "); }
            sig.push_str(&format!("{}: f32", pn));
        }
        out.push_str(&format!("fn {}({}) {{\n", lila_name, sig));
        for pre in &self.prelude {
            out.push_str(&format!("  {}\n", pre));
        }
        for d in &self.decls {
            out.push_str(&format!("  let {} = 0.0f;\n", d));
        }
        out.push_str("  let __pc = 0;\n");
        out.push_str("  while (__pc >= 0) {\n");
        let indent = "      ";
        let nblocks = self.blocks.len();
        for bi in 0..nblocks {
            let head = format!("if (__pc == {}) {{", bi);
            out.push_str(&format!("    {}\n", head));
            for s in &self.blocks[bi].stmts {
                out.push_str(&format!("{}{}\n", indent, s));
            }
            let term = self.blocks[bi].term.clone();
            match term {
                Some(CTerm::Goto(t)) => out.push_str(&format!("{}__pc = {};\n", indent, t)),
                Some(CTerm::Branch(c, a, b)) => {
                    out.push_str(&format!("{}if ({}) {{ __pc = {}; }} else {{ __pc = {}; }}\n", indent, c, a, b));
                }
                Some(CTerm::Return(Some(v))) => {
                    if self.is_void { out.push_str(&format!("{}return;\n", indent)); }
                    else { out.push_str(&format!("{}return {};\n", indent, v)); }
                }
                Some(CTerm::Return(None)) => {
                    if self.is_void { out.push_str(&format!("{}return;\n", indent)); }
                    else { out.push_str(&format!("{}return 0.0f;\n", indent)); }
                }
                None => {
                    if self.is_void { out.push_str(&format!("{}return;\n", indent)); }
                    else { out.push_str(&format!("{}return 0.0f;\n", indent)); }
                }
            }
            out.push_str("    }\n");
        }
        if self.is_void {
            out.push_str("    if (__pc < 0) { return; }\n");
        } else {
            out.push_str("    if (__pc < 0) { return 0.0f; }\n");
        }
        out.push_str("  }\n}\n");
        Ok(out)
    }
}
const JS_HELPERS: &str = r#"
fn __js_alloc(n: f32) {
  let h = __heap;
  let e = h + n;
  if (e > 16300.0f) { return 0.0f; }
  let i = h;
  while (i < e) {
    __mem[int(i)] = 0.0f;
    i = i + 1.0f;
  }
  __heap = e;
  return h;
}
fn __js_seq_new(cap: f32) {
  let h = __js_alloc(1.0f);
  let b = __js_alloc(2.0f + cap);
  __mem[int(h)] = b;
  __mem[int(b)] = 0.0f;
  __mem[int(b + 1.0f)] = cap;
  return h;
}
fn __js_array_len_new(n: f32) {
  let cap = n + 16.0f;
  let h = __js_seq_new(cap);
  let b = __mem[int(h)];
  __mem[int(b)] = n;
  return h;
}
fn __js_ta_new(n: f32) {
  let h = __js_alloc(1.0f);
  let b = __js_alloc(2.0f + n);
  __mem[int(h)] = b;
  __mem[int(b)] = n;
  __mem[int(b + 1.0f)] = n;
  return h;
}
fn __js_len(h: f32) {
  let b = __mem[int(h)];
  return __mem[int(b)];
}
fn __js_arr_get(h: f32, idx: f32) {
  let b = __mem[int(h)];
  let n = __mem[int(b)];
  if (idx < 0.0f) { return 0.0f; }
  if (idx >= n) { return 0.0f; }
  return __mem[int(b + 2.0f + idx)];
}
fn __js_arr_set(h: f32, idx: f32, v: f32) {
  let b = __mem[int(h)];
  let n = __mem[int(b)];
  if (idx < 0.0f) { return v; }
  if (idx >= n) { return v; }
  __mem[int(b + 2.0f + idx)] = v;
  return v;
}
fn __js_arr_push(h: f32, v: f32) {
  let b = __mem[int(h)];
  let n = __mem[int(b)];
  let cap = __mem[int(b + 1.0f)];
  if (n >= cap) {
    let nc = cap * 2.0f + 8.0f;
    let nb = __js_alloc(2.0f + nc);
    __mem[int(nb)] = n;
    __mem[int(nb + 1.0f)] = nc;
    let i = 0.0f;
    while (i < n) {
      __mem[int(nb + 2.0f + i)] = __mem[int(b + 2.0f + i)];
      i = i + 1.0f;
    }
    __mem[int(h)] = nb;
    b = nb;
    cap = nc;
  }
  __mem[int(b + 2.0f + n)] = v;
  __mem[int(b)] = n + 1.0f;
  return n + 1.0f;
}
fn __js_arr_pop(h: f32) {
  let b = __mem[int(h)];
  let n = __mem[int(b)];
  if (n <= 0.0f) { return 0.0f; }
  let v = __mem[int(b + 2.0f + n - 1.0f)];
  __mem[int(b)] = n - 1.0f;
  return v;
}
fn __js_ta_get(h: f32, idx: f32) {
  let b = __mem[int(h)];
  let n = __mem[int(b)];
  if (idx < 0.0f) { return 0.0f; }
  if (idx >= n) { return 0.0f; }
  return __mem[int(b + 2.0f + idx)];
}
fn __js_ta_set_f32(h: f32, idx: f32, v: f32) {
  let b = __mem[int(h)];
  let n = __mem[int(b)];
  if (idx < 0.0f) { return v; }
  if (idx >= n) { return v; }
  __mem[int(b + 2.0f + idx)] = v;
  return v;
}
fn __js_ta_set_u16(h: f32, idx: f32, v: f32) {
  let b = __mem[int(h)];
  let n = __mem[int(b)];
  if (idx < 0.0f) { return 0.0f; }
  if (idx >= n) { return 0.0f; }
  let iv = int(v);
  let m = iv % 65536;
  if (m < 0) { m = m + 65536; }
  __mem[int(b + 2.0f + idx)] = f32(m);
  return f32(m);
}
fn __js_ta_set_u8(h: f32, idx: f32, v: f32) {
  let b = __mem[int(h)];
  let n = __mem[int(b)];
  if (idx < 0.0f) { return 0.0f; }
  if (idx >= n) { return 0.0f; }
  let iv = int(v);
  let m = iv % 256;
  if (m < 0) { m = m + 256; }
  __mem[int(b + 2.0f + idx)] = f32(m);
  return f32(m);
}
fn __js_trunc(x: f32) {
  let i = int(x);
  return f32(i);
}
fn __js_floor(x: f32) {
  let i = int(x);
  if (f32(i) > x) { i = i - 1; }
  return f32(i);
}
fn __js_ceil(x: f32) {
  let i = int(x);
  if (f32(i) < x) { i = i + 1; }
  return f32(i);
}
fn __js_round(x: f32) {
  if (x >= 0.0f) { return __js_floor(x + 0.5f); }
  return __js_ceil(x - 0.5f);
}
fn __js_abs(x: f32) {
  if (x < 0.0f) { return 0.0f - x; }
  return x;
}
fn __js_min(a: f32, b: f32) {
  if (a < b) { return a; }
  return b;
}
fn __js_max(a: f32, b: f32) {
  if (a > b) { return a; }
  return b;
}
fn __js_mod(a: f32, b: f32) {
  return a - __js_trunc(a / b) * b;
}
fn __js_and(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x & y);
}
fn __js_or(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x | y);
}
fn __js_xor(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x ^ y);
}
fn __js_shl(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x << y);
}
fn __js_shr(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x >> y);
}
"#;

impl ProgramCompiler {
    fn compile_top_named(&mut self, name: &str) -> Result<String, String> {
        let info = self.top_fns.get(name).cloned().ok_or_else(|| format!("internal: missing fn {}", name))?;
        let mut fc = FunctionCompiler::new(
            self, Vec::new(), info.lila_name.clone(), &info.params, &info.body,
            false, false, None, false, false,
        )?;
        fc.compile_stmts(&info.body)?;
        fc.finish_text(&info.lila_name)
    }

    fn compile_closure_fn(
        &mut self,
        meta: &ArrowMeta,
        parent_scopes: Vec<ScopeFrame>,
        method_class: Option<usize>,
        in_ctor: bool,
    ) -> Result<String, String> {
        let mut fc = FunctionCompiler::new(
            self, parent_scopes, meta.lila_name.clone(), &meta.params, &meta.body,
            true, false, method_class, in_ctor, false,
        )?;
        fc.compile_stmts(&meta.body)?;
        fc.finish_text(&meta.lila_name)
    }

    fn compile_method_fn(&mut self, cid: usize, decl: &MethodDecl, is_ctor: bool) -> Result<String, String> {
        let lila_name = if is_ctor { self.ctor_lila_name(cid) } else { self.method_lila_name(cid, &decl.name) };
        let mut fc = FunctionCompiler::new(
            self, Vec::new(), lila_name.clone(), &decl.params, &decl.body,
            false, false, Some(cid), is_ctor, false,
        )?;
        fc.compile_stmts(&decl.body)?;
        fc.finish_text(&lila_name)
    }

    fn compile_init(&mut self) -> Result<String, String> {
        let user_body = self.top_fns.get("init").map(|i| i.body.clone()).unwrap_or_default();
        let extra = self.prog.init_stmts.clone();
        let mut body = user_body;
        body.extend(extra);
        let global_inits: Vec<(String, Expr)> = self.globals.iter()
            .filter_map(|g| g.init.clone().map(|e| (g.lila_name.clone(), e)))
            .collect();
        // any arrow in a global initializer is lowered inside init; mark init env if needed
        let extra_func = self.arrow_meta.values().any(|_| false)
            || global_inits.iter().any(|(_, e)| expr_has_func(e));
        let mut fc = FunctionCompiler::new(
            self, Vec::new(), "init".to_string(), &[], &body,
            false, true, None, false, extra_func,
        )?;
        for (lila, expr) in &global_inits {
            let v = fc.lower_expr(expr)?;
            let vc = FunctionCompiler::as_f32(&v);
            fc.emit_stmt(format!("{} = {};", lila, vc));
        }
        fc.compile_stmts(&body)?;
        fc.finish_text("init")
    }

    fn compile_system(&mut self, name: &str, body: &[Stmt]) -> Result<String, String> {
        let mut fc = FunctionCompiler::new(
            self, Vec::new(), name.to_string(), &[], body,
            false, true, None, false, false,
        )?;
        fc.compile_stmts(body)?;
        fc.finish_text(name)
    }

    fn emit_call_helpers(&self) -> String {
        let mut out = String::new();
        let mut arities: Vec<usize> = self.arity_helpers_needed.iter().cloned().collect();
        arities.sort();
        for arity in arities {
            let mut sig = String::from("__ch: f32");
            let mut call_args = Vec::new();
            call_args.push("__env".to_string());
            for i in 0..arity {
                sig.push_str(&format!(", __a{}: f32", i));
                call_args.push(format!("__a{}", i));
            }
            let mut body = String::new();
            body.push_str("  let __fid = __mem[int(__ch)];\n");
            body.push_str("  let __env = __mem[int(__ch + 1.0f)];\n");
            let mut entries: Vec<&ClosureEntry> = self.closure_entries.iter()
                .filter(|e| e.compiled && e.arity == arity).collect();
            entries.sort_by_key(|e| e.id);
            for e in entries {
                body.push_str(&format!(
                    "  if (__fid == {}.0f) {{ return {}({}); }}\n",
                    e.id + 1, e.call_name, call_args.join(", ")
                ));
            }
            body.push_str("  return 0.0f;\n");
            out.push_str(&format!("fn __calld{}({}) {{\n{}}}\n", arity, sig, body));
        }
        out
    }

    fn compile_all(&mut self) -> Result<String, String> {
        // top-level helper functions
        for name in self.top_fn_order.clone() {
            let info = self.top_fns.get(&name).unwrap().clone();
            if info.is_system { continue; }
            let text = self.compile_top_named(&name)?;
            self.fn_texts.push(text);
        }
        // class constructors and methods (sorted method names for deterministic output)
        for cid in 0..self.classes.len() {
            if let Some(ct) = self.classes[cid].ctor.clone() {
                let text = self.compile_method_fn(cid, &ct, true)?;
                self.fn_texts.push(text);
            }
            let mut mnames: Vec<String> = self.classes[cid].own_methods.keys().cloned().collect();
            mnames.sort();
            for mname in mnames {
                let decl = self.classes[cid].own_methods.get(&mname).unwrap().clone();
                let text = self.compile_method_fn(cid, &decl, false)?;
                self.fn_texts.push(text);
            }
        }
        // init / update / draw
        let init_text = self.compile_init()?;
        self.fn_texts.push(init_text);
        let update_body = self.top_fns.get("update").map(|i| i.body.clone()).unwrap_or_default();
        let update_text = self.compile_system("update", &update_body)?;
        self.fn_texts.push(update_text);
        if let Some(info) = self.top_fns.get("draw").cloned() {
            let draw_text = self.compile_system("draw", &info.body)?;
            self.fn_texts.push(draw_text);
        }

        // every arrow actually evaluated has been compiled; mark any remaining ones uncompiled
        let mut text = String::new();
        text.push_str("game { title: \"TSG\" width: 96 height: 64 wrap: false }\n");
        text.push_str("global {\n");
        text.push_str("  arr f32[16384] __mem;\n");
        text.push_str("  arr u32[16384] __ssa_regs;\n");
        for g in &self.globals {
            text.push_str(&format!("  {}: f32 = 0.0\n", g.lila_name));
        }
        text.push_str("  __heap: f32 = 0.0\n");
        text.push_str("  __ssa_fp: u16 = 0\n");
        text.push_str("}\n");
        // Emit only the runtime helper functions reachable from the lowered
        // program (the VM caps total decoded instructions at 8192).
        let mut chunks: Vec<(String, String)> = Vec::new();
        let mut cur_name = String::new();
        let mut cur = String::new();
        for line in JS_HELPERS.lines() {
            if line.starts_with("fn __js_") {
                if !cur_name.is_empty() { chunks.push((cur_name.clone(), cur.clone())); }
                cur_name = line[3..].trim_start().split('(').next().unwrap_or("").trim().to_string();
                cur.clear();
            }
            if !cur_name.is_empty() { cur.push_str(line); cur.push('\n'); }
        }
        if !cur_name.is_empty() { chunks.push((cur_name, cur)); }
        let mut all_user = String::new();
        for t in &self.closures_text { all_user.push_str(t); all_user.push('\n'); }
        for t in &self.fn_texts { all_user.push_str(t); all_user.push('\n'); }
        all_user.push_str(&self.emit_call_helpers());
        let mut needed: HashSet<String> = HashSet::new();
        let mut scan = all_user.clone();
        loop {
            let mut added = false;
            let bytes = scan.as_bytes();
            let mut i = 0;
            while i + 5 <= bytes.len() {
                if &bytes[i..i+5] == b"__js_" {
                    let mut j = i + 5;
                    while j < bytes.len() && ((bytes[j] as char).is_ascii_alphanumeric() || bytes[j] == b'_') { j += 1; }
                    let name = &scan[i..j];
                    if !needed.contains(name) && chunks.iter().any(|(cn, _)| cn == name) {
                        needed.insert(name.to_string());
                        added = true;
                    }
                    i = j;
                } else { i += 1; }
            }
            if !added { break; }
            scan = needed.iter().filter_map(|n| chunks.iter().find(|(cn, _)| cn == n).map(|(_, t)| t.clone())).collect::<Vec<_>>().join("\n");
        }
        for (cn, chunk) in &chunks {
            if needed.contains(cn) { text.push_str(chunk); }
        }
        for t in &self.closures_text {
            text.push_str(t);
            text.push('\n');
        }
        for t in &self.fn_texts {
            text.push_str(t);
            text.push('\n');
        }
        text.push_str(&self.emit_call_helpers());
        Ok(text)
    }
}

pub fn looks_like_general_ts(text: &str) -> bool {
    // Only dispatched when the legacy subset front rejects the file: the scan
    // looks for constructs the legacy frontend does not implement at all.
    let lex = match HostLexer::tokenize(text) {
        Ok(t) => t,
        Err(_) => return false,
    };
    let mut i = 0;
    while i < lex.len() {
        match &lex[i].tok {
            Tok::Ident(s) => {
                match s.as_str() {
                    "extends" | "do" | "switch" | "Float32Array" | "Uint16Array" | "Uint8Array" => return true,
                    "of" | "in" => {
                        // only meaningful inside parentheses/for; coarse scan safe because fallback validates
                        if i > 0 { return true; }
                    }
                    _ => {}
                }
            }
            Tok::Punct("=>") => return true,
            _ => {}
        }
        i += 1;
    }
    // new inside a function body / labels
    let has_new = lex.iter().any(|t| matches!(&t.tok, Tok::Ident(s) if s == "new"));
    if has_new {
        // If the legacy parser succeeded, we never reach this scan; reaching it
        // with `new` means the legacy path rejected it (e.g. new in a function).
        return true;
    }
    false
}

pub fn compile_general_ts(path: &str, text: &str) -> Result<String, String> {
    let toks = HostLexer::tokenize(text).map_err(|e| format!("front/general-ts {}: {}", path, e))?;
    let mut p = Parser::new(toks);
    let prog = p.parse_program()?;
    let mut pc = ProgramCompiler::new(prog)?;
    pc.compile_all()
}
