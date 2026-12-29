//! Lua 5.4 subset front end (Slice 15a): lexer/parser, type inference and
//! mechanical lowering to verified LILA-SSA. Numbers are f32; tables are
//! generational SimArena handles.

use std::collections::{HashMap, HashSet};

use crate::front::lua_lex::{lerr, lex, LTok, Token};

#[path = "lua_lower.rs"]
mod lower;
pub use lower::{compile_lua, synthetic_source};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Pos {
    pub line: u32,
    pub col: u32,
}

#[derive(Clone, Debug)]
pub struct Expr {
    pub k: LExpr,
    pub pos: Pos,
}

#[derive(Clone, Debug)]
pub enum LExpr {
    Num(f32),
    Bool(bool),
    Str(String),
    Nil,
    Ident(String),
    Bin(String, Box<Expr>, Box<Expr>),
    Un(String, Box<Expr>),
    Call(Box<Expr>, Vec<Expr>),
    Index(Box<Expr>, Box<Expr>),
    Field(Box<Expr>, String),
    Table(Vec<(Option<Expr>, Expr)>),
    Func(usize),
}

#[derive(Clone, Debug)]
pub enum LStmt {
    Local(Vec<String>, Vec<Expr>),
    LocalFunc(String, usize),
    Assign(Vec<Expr>, Vec<Expr>),
    Call(Expr),
    If(Vec<(Expr, Vec<LStmt>)>, Vec<LStmt>),
    While(Expr, Vec<LStmt>),
    Repeat(Vec<LStmt>, Expr),
    ForNum(String, Expr, Expr, Option<Expr>, Vec<LStmt>),
    ForGen(Vec<String>, Expr, Vec<LStmt>),
    Return(Vec<Expr>),
    Break,
    Do(Vec<LStmt>),
}

#[derive(Clone, Debug)]
pub struct FuncDef {
    pub id: usize,
    pub name: Option<String>,
    pub params: Vec<String>,
    pub body: Vec<LStmt>,
    pub pos: Pos,
}

#[derive(Clone, Debug)]
pub struct LuaProgram {
    pub funcs: Vec<FuncDef>,
    pub main: Vec<LStmt>,
}

pub struct Parser {
    toks: Vec<Token>,
    pos: usize,
    next_id: usize,
    funcs: Vec<FuncDef>,
}

impl Parser {
    pub fn new(toks: Vec<Token>) -> Parser {
        Parser { toks, pos: 0, next_id: 0, funcs: Vec::new() }
    }
    fn cur(&self) -> &Token {
        self.toks.get(self.pos).unwrap_or_else(|| self.toks.last().unwrap())
    }
    fn peek(&self, n: usize) -> &Token {
        self.toks.get(self.pos + n).unwrap_or_else(|| self.toks.last().unwrap())
    }
    fn at_pos(&self) -> Pos { Pos { line: self.cur().line, col: self.cur().col } }
    fn bump(&mut self) -> Token {
        let t = self.cur().clone();
        if self.pos + 1 < self.toks.len() { self.pos += 1; }
        t
    }
    fn err(&self, code: &str, msg: impl Into<String>) -> String {
        let p = self.at_pos();
        lerr(code, p.line, p.col, msg)
    }
    fn is_kw(&self, k: &str) -> bool { matches!(&self.cur().tok, LTok::Kw(x) if *x == k) }
    fn is_sym(&self, s: &str) -> bool { matches!(&self.cur().tok, LTok::Sym(x) if *x == s) }
    fn eat_kw(&mut self, k: &str) -> bool { if self.is_kw(k) { self.bump(); true } else { false } }
    fn eat_sym(&mut self, s: &str) -> bool { if self.is_sym(s) { self.bump(); true } else { false } }
    fn expect_kw(&mut self, k: &str) -> Result<(), String> {
        if self.eat_kw(k) { Ok(()) } else { Err(self.err("SYNTAX", format!("expected '{}', found {:?}", k, self.cur().tok))) }
    }
    fn expect_sym(&mut self, s: &str) -> Result<(), String> {
        if self.eat_sym(s) { Ok(()) } else { Err(self.err("SYNTAX", format!("expected '{}', found {:?}", s, self.cur().tok))) }
    }
    fn expect_ident(&mut self) -> Result<String, String> {
        match &self.cur().tok {
            LTok::Ident(s) => { let s = s.clone(); self.bump(); Ok(s) }
            _ => Err(self.err("SYNTAX", format!("expected identifier, found {:?}", self.cur().tok))),
        }
    }
    fn new_func(&mut self, name: Option<String>, params: Vec<String>, body: Vec<LStmt>, pos: Pos) -> usize {
        let id = self.next_id;
        self.next_id += 1;
        self.funcs.push(FuncDef { id, name, params, body, pos });
        id
    }

    pub fn parse_program(mut self) -> Result<LuaProgram, String> {
        let mut main = Vec::new();
        while !matches!(self.cur().tok, LTok::Eof) {
            if self.eat_sym(";") { continue; }
            if self.is_kw("goto") {
                return Err(self.err("UNSUPPORTED_GOTO", "goto is not in the Lua subset"));
            }
            if self.is_kw("function") {
                let p = self.at_pos();
                self.bump();
                let name = self.expect_ident()?;
                if self.is_sym(":") || self.is_sym(".") {
                    return Err(self.err("UNSUPPORTED_METHOD", "method/dotted function declarations are not in the Lua subset"));
                }
                let params = self.parse_params()?;
                let body = self.parse_block()?;
                self.expect_kw("end")?;
                self.new_func(Some(name), params, body, p);
                continue;
            }
            let st = self.parse_stmt()?;
            if let Some(s) = st { main.push(s); }
        }
        Ok(LuaProgram { funcs: self.funcs, main })
    }

    fn parse_params(&mut self) -> Result<Vec<String>, String> {
        self.expect_sym("(")?;
        let mut ps = Vec::new();
        if !self.is_sym(")") {
            loop {
                ps.push(self.expect_ident()?);
                if self.eat_sym(",") { continue; }
                break;
            }
        }
        self.expect_sym(")")?;
        Ok(ps)
    }

    fn parse_block(&mut self) -> Result<Vec<LStmt>, String> {
        let mut out = Vec::new();
        while !matches!(self.cur().tok, LTok::Eof)
            && !self.is_kw("end") && !self.is_kw("else") && !self.is_kw("elseif") && !self.is_kw("until")
        {
            if self.eat_sym(";") { continue; }
            if let Some(s) = self.parse_stmt()? { out.push(s); }
        }
        Ok(out)
    }

    fn parse_stmt(&mut self) -> Result<Option<LStmt>, String> {
        if self.eat_sym(";") { return Ok(None); }
        if self.is_kw("goto") {
            return Err(self.err("UNSUPPORTED_GOTO", "goto is not in the Lua subset"));
        }
        if self.is_sym("::") {
            return Err(self.err("UNSUPPORTED_GOTO", "labels are not in the Lua subset"));
        }
        if self.eat_kw("break") { return Ok(Some(LStmt::Break)); }
        if self.eat_kw("do") {
            let b = self.parse_block()?;
            self.expect_kw("end")?;
            return Ok(Some(LStmt::Do(b)));
        }
        if self.is_kw("return") {
            self.bump();
            if matches!(self.cur().tok, LTok::Eof) || self.is_kw("end") || self.is_kw("else")
                || self.is_kw("elseif") || self.is_kw("until") || self.is_sym(";")
            {
                self.eat_sym(";");
                return Ok(Some(LStmt::Return(Vec::new())));
            }
            let mut vals = Vec::new();
            loop {
                vals.push(self.parse_expr()?);
                if !self.eat_sym(",") { break; }
            }
            self.eat_sym(";");
            return Ok(Some(LStmt::Return(vals)));
        }
        if self.is_kw("local") {
            self.bump();
            if self.eat_kw("function") {
                let p = self.at_pos();
                let name = self.expect_ident()?;
                let params = self.parse_params()?;
                let body = self.parse_block()?;
                self.expect_kw("end")?;
                let id = self.new_func(None, params, body, p);
                return Ok(Some(LStmt::LocalFunc(name, id)));
            }
            let mut names = Vec::new();
            loop {
                names.push(self.expect_ident()?);
                if !self.eat_sym(",") { break; }
            }
            let mut vals = Vec::new();
            if self.eat_sym("=") {
                loop {
                    vals.push(self.parse_expr()?);
                    if !self.eat_sym(",") { break; }
                }
            }
            self.eat_sym(";");
            return Ok(Some(LStmt::Local(names, vals)));
        }
        if self.is_kw("if") {
            self.bump();
            let cond = self.parse_expr()?;
            self.expect_kw("then")?;
            let then_b = self.parse_block()?;
            let mut arms = vec![(cond, then_b)];
            while self.eat_kw("elseif") {
                let c = self.parse_expr()?;
                self.expect_kw("then")?;
                let b = self.parse_block()?;
                arms.push((c, b));
            }
            let else_b = if self.eat_kw("else") { self.parse_block()? } else { Vec::new() };
            self.expect_kw("end")?;
            return Ok(Some(LStmt::If(arms, else_b)));
        }
        if self.is_kw("while") {
            self.bump();
            let cond = self.parse_expr()?;
            self.expect_kw("do")?;
            let b = self.parse_block()?;
            self.expect_kw("end")?;
            return Ok(Some(LStmt::While(cond, b)));
        }
        if self.is_kw("repeat") {
            self.bump();
            let b = self.parse_block()?;
            self.expect_kw("until")?;
            let cond = self.parse_expr()?;
            return Ok(Some(LStmt::Repeat(b, cond)));
        }
        if self.is_kw("for") {
            self.bump();
            let first = self.expect_ident()?;
            if self.eat_sym("=") {
                let start = self.parse_expr()?;
                self.expect_sym(",")?;
                let stop = self.parse_expr()?;
                let step = if self.eat_sym(",") { Some(self.parse_expr()?) } else { None };
                self.expect_kw("do")?;
                let b = self.parse_block()?;
                self.expect_kw("end")?;
                return Ok(Some(LStmt::ForNum(first, start, stop, step, b)));
            }
            let mut vars = vec![first];
            while self.eat_sym(",") { vars.push(self.expect_ident()?); }
            self.expect_kw("in")?;
            let iter = self.parse_expr()?;
            if self.is_sym(",") {
                return Err(self.err("UNSUPPORTED_GENERIC_ITER", "generic for needs one table iterator (ipairs/pairs)"));
            }
            self.expect_kw("do")?;
            let b = self.parse_block()?;
            self.expect_kw("end")?;
            return Ok(Some(LStmt::ForGen(vars, iter, b)));
        }
        if self.is_kw("function") {
            let p = self.at_pos();
            self.bump();
            let name = self.expect_ident()?;
            let params = self.parse_params()?;
            let body = self.parse_block()?;
            self.expect_kw("end")?;
            let id = self.new_func(None, params, body, p);
            return Ok(Some(LStmt::LocalFunc(name, id)));
        }
        let e = self.parse_expr()?;
        if self.is_sym("=") || self.is_sym(",") {
            let mut targets = vec![e];
            while self.eat_sym(",") { targets.push(self.parse_expr()?); }
            self.expect_sym("=")?;
            let mut vals = Vec::new();
            loop {
                vals.push(self.parse_expr()?);
                if !self.eat_sym(",") { break; }
            }
            for t in &targets {
                if !matches!(t.k, LExpr::Ident(_) | LExpr::Index(..) | LExpr::Field(..)) {
                    return Err(lerr("SYNTAX", t.pos.line, t.pos.col, "invalid assignment target"));
                }
            }
            self.eat_sym(";");
            return Ok(Some(LStmt::Assign(targets, vals)));
        }
        if !matches!(e.k, LExpr::Call(..)) {
            return Err(lerr("SYNTAX", e.pos.line, e.pos.col, "expression statement must be a call"));
        }
        self.eat_sym(";");
        Ok(Some(LStmt::Call(e)))
    }

    fn parse_expr(&mut self) -> Result<Expr, String> { self.parse_bin(0) }

    fn bin_bp(&self) -> Option<(String, u8, u8, bool)> {
        match &self.cur().tok {
            LTok::Kw("or") => Some(("or".into(), 1, 1, false)),
            LTok::Kw("and") => Some(("and".into(), 2, 2, false)),
            LTok::Sym("<") => Some(("<".into(), 3, 3, false)),
            LTok::Sym(">") => Some((">".into(), 3, 3, false)),
            LTok::Sym("<=") => Some(("<=".into(), 3, 3, false)),
            LTok::Sym(">=") => Some((">=".into(), 3, 3, false)),
            LTok::Sym("==") => Some(("==".into(), 3, 3, false)),
            LTok::Sym("~=") => Some(("~=".into(), 3, 3, false)),
            LTok::Sym("..") => Some(("..".into(), 4, 4, true)),
            LTok::Sym("+") => Some(("+".into(), 5, 5, false)),
            LTok::Sym("-") => Some(("-".into(), 5, 5, false)),
            LTok::Sym("*") => Some(("*".into(), 6, 6, false)),
            LTok::Sym("/") => Some(("/".into(), 6, 6, false)),
            LTok::Sym("//") => Some(("//".into(), 6, 6, false)),
            LTok::Sym("%") => Some(("%".into(), 6, 6, false)),
            LTok::Sym("^") => Some(("^".into(), 8, 7, true)),
            _ => None,
        }
    }

    fn parse_bin(&mut self, min_bp: u8) -> Result<Expr, String> {
        let mut lhs = self.parse_unary()?;
        loop {
            let Some((op, lbp, rbp, right)) = self.bin_bp() else { break; };
            if lbp < min_bp { break; }
            self.bump();
            let rhs = self.parse_bin(if right { rbp } else { rbp + 1 })?;
            let pos = lhs.pos;
            lhs = Expr { k: LExpr::Bin(op, Box::new(lhs), Box::new(rhs)), pos };
        }
        Ok(lhs)
    }

    fn parse_unary(&mut self) -> Result<Expr, String> {
        let pos = self.at_pos();
        if self.eat_sym("-") {
            let e = self.parse_unary()?;
            return Ok(Expr { k: LExpr::Un("-".into(), Box::new(e)), pos });
        }
        if self.is_kw("not") {
            self.bump();
            let e = self.parse_unary()?;
            return Ok(Expr { k: LExpr::Un("not".into(), Box::new(e)), pos });
        }
        if self.eat_sym("#") {
            let e = self.parse_unary()?;
            return Ok(Expr { k: LExpr::Un("#".into(), Box::new(e)), pos });
        }
        if self.eat_sym("+") {
            return self.parse_unary();
        }
        self.parse_postfix()
    }

    fn parse_postfix(&mut self) -> Result<Expr, String> {
        let mut e = self.parse_primary()?;
        loop {
            let pos = self.at_pos();
            if self.eat_sym("[") {
                let idx = self.parse_expr()?;
                self.expect_sym("]")?;
                e = Expr { k: LExpr::Index(Box::new(e), Box::new(idx)), pos };
            } else if self.eat_sym(".") {
                let name = self.expect_ident()?;
                e = Expr { k: LExpr::Field(Box::new(e), name), pos };
            } else if self.eat_sym(":") {
                return Err(lerr("UNSUPPORTED_METHOD", pos.line, pos.col, "method calls use ':' and are not in the Lua subset"));
            } else if self.is_sym("(") || matches!(self.cur().tok, LTok::Str(_) | LTok::Sym("{")) {
                let args = if self.eat_sym("(") {
                    let mut a = Vec::new();
                    if !self.is_sym(")") {
                        loop {
                            a.push(self.parse_expr()?);
                            if !self.eat_sym(",") { break; }
                        }
                    }
                    self.expect_sym(")")?;
                    a
                } else if let LTok::Str(s) = self.cur().tok.clone() {
                    self.bump();
                    vec![Expr { k: LExpr::Str(s), pos }]
                } else {
                    vec![self.parse_primary()?]
                };
                e = Expr { k: LExpr::Call(Box::new(e), args), pos };
            } else {
                break;
            }
        }
        Ok(e)
    }

    fn parse_primary(&mut self) -> Result<Expr, String> {
        let pos = self.at_pos();
        match self.cur().tok.clone() {
            LTok::Num(v) => { self.bump(); Ok(Expr { k: LExpr::Num(v), pos }) }
            LTok::Str(s) => { self.bump(); Ok(Expr { k: LExpr::Str(s), pos }) }
            LTok::Kw("true") => { self.bump(); Ok(Expr { k: LExpr::Bool(true), pos }) }
            LTok::Kw("false") => { self.bump(); Ok(Expr { k: LExpr::Bool(false), pos }) }
            LTok::Kw("nil") => { self.bump(); Ok(Expr { k: LExpr::Nil, pos }) }
            LTok::Kw("function") => {
                self.bump();
                let params = self.parse_params()?;
                let body = self.parse_block()?;
                self.expect_kw("end")?;
                let id = self.new_func(None, params, body, pos);
                Ok(Expr { k: LExpr::Func(id), pos })
            }
            LTok::Sym("{") => {
                self.bump();
                let mut fields = Vec::new();
                while !self.is_sym("}") {
                    if self.eat_sym("[") {
                        let key = self.parse_expr()?;
                        self.expect_sym("]")?;
                        self.expect_sym("=")?;
                        let val = self.parse_expr()?;
                        fields.push((Some(key), val));
                    } else if matches!(self.cur().tok, LTok::Ident(_)) && matches!(self.peek(1).tok, LTok::Sym("=")) {
                        let name = self.expect_ident()?;
                        self.bump();
                        let val = self.parse_expr()?;
                        fields.push((Some(Expr { k: LExpr::Str(name), pos }), val));
                    } else {
                        let val = self.parse_expr()?;
                        fields.push((None, val));
                    }
                    if !(self.eat_sym(",") || self.eat_sym(";")) { break; }
                }
                self.expect_sym("}")?;
                Ok(Expr { k: LExpr::Table(fields), pos })
            }
            LTok::Sym("(") => {
                self.bump();
                let e = self.parse_expr()?;
                self.expect_sym(")")?;
                Ok(e)
            }
            LTok::Ident(s) => { self.bump(); Ok(Expr { k: LExpr::Ident(s), pos }) }
            other => Err(lerr("SYNTAX", pos.line, pos.col, format!("unexpected token {:?}", other))),
        }
    }
}

pub fn parse(src: &str) -> Result<LuaProgram, String> {
    let toks = lex(src)?;
    Parser::new(toks).parse_program()
}

// ============================================================================
// Type inference (f32 number / bool / table handle / compile-time string)
// ============================================================================

#[derive(Clone, Debug, PartialEq)]
pub enum LTy {
    Unknown,
    Nil,
    Num,
    Bool,
    Table,
    Str,
    Dyn,
    Closure(usize),
    Void,
}

impl LTy {
    pub fn name(&self) -> String {
        match self {
            LTy::Unknown => "unknown".into(),
            LTy::Nil => "nil".into(),
            LTy::Num => "number(f32)".into(),
            LTy::Bool => "bool".into(),
            LTy::Table => "table".into(),
            LTy::Str => "string".into(),
            LTy::Dyn => "dynamic".into(),
            LTy::Closure(id) => format!("function#{}", id),
            LTy::Void => "void".into(),
        }
    }
    pub fn is_runtime(&self) -> bool { matches!(self, LTy::Num | LTy::Bool | LTy::Table | LTy::Str | LTy::Nil | LTy::Dyn) }
}

fn join_ty(a: &LTy, b: &LTy) -> LTy {
    if *b == LTy::Unknown { return a.clone(); }
    if *a == LTy::Unknown { return b.clone(); }
    if a == b { return a.clone(); }
    if matches!(a, LTy::Void) || matches!(b, LTy::Void) { return LTy::Void; }
    // Lua is dynamically typed: nil, strings and mixed concrete values join
    // into the tagged dynamic value type.
    LTy::Dyn
}
fn unify(a: &mut LTy, b: &LTy, _pos: Pos) -> Result<(), String> {
    *a = join_ty(a, b);
    Ok(())
}

pub struct Types {
    pub globals: HashMap<String, LTy>,
    pub params: HashMap<usize, Vec<LTy>>,
    pub rets: HashMap<usize, LTy>,
    pub ret_lists: HashMap<usize, Vec<LTy>>,
    pub has_ret: HashSet<usize>,
    pub caps: HashMap<usize, Vec<(String, LTy)>>,
    pub funcs_by_name: HashMap<String, usize>,
    pub defs: HashMap<usize, FuncDef>,
}

fn is_known_global_name(n: &str) -> bool {
    n == "print" || n == "string" || n == "math" || n == "pairs" || n == "ipairs"
        || n == "pcall" || n == "xpcall" || n == "error" || n == "assert"
        || n == "debug" || n.starts_with("debug.") || n == "traceback"
        || n == "require" || n == "coroutine" || n.starts_with("coroutine.")
        || n == "setmetatable" || n == "getmetatable" || n == "rawget" || n == "rawset" || n == "__index"
        || n == "io" || n.starts_with("io.") || n == "os" || n.starts_with("os.")
        || n == "tostring" || n == "tonumber" || n == "select" || n == "type"
}

impl Types {
    fn new(prog: &LuaProgram) -> Types {
        let mut funcs_by_name = HashMap::new();
        let mut params = HashMap::new();
        let mut rets = HashMap::new();
        let mut ret_lists = HashMap::new();
        let mut defs = HashMap::new();
        for f in &prog.funcs {
            if let Some(n) = &f.name { funcs_by_name.insert(n.clone(), f.id); }
            params.insert(f.id, vec![LTy::Unknown; f.params.len()]);
            rets.insert(f.id, LTy::Unknown);
            ret_lists.insert(f.id, Vec::new());
            defs.insert(f.id, f.clone());
        }
        let mut globals = HashMap::new();
        for f in &prog.funcs {
            for (n, _) in globals_in_body(&f.body) { globals.entry(n).or_insert(LTy::Unknown); }
        }
        for (n, _) in globals_in_body(&prog.main) { globals.entry(n).or_insert(LTy::Unknown); }
        Types { globals, params, rets, ret_lists, has_ret: HashSet::new(), caps: HashMap::new(), funcs_by_name, defs }
    }

    fn infer_func(&mut self, id: usize, strict: bool) -> Result<(), String> {
        let Some(def) = self.defs.get(&id).cloned() else { return Ok(()); };
        let ptys = self.params.get(&id).cloned().unwrap_or_default();
        let mut env: HashMap<String, LTy> = HashMap::new();
        for (i, p) in def.params.iter().enumerate() {
            env.insert(p.clone(), ptys.get(i).cloned().unwrap_or(LTy::Unknown));
        }
        if let Some(caps) = self.caps.get(&id).cloned() {
            for (n, t) in caps { env.entry(n).or_insert(t); }
        }
        self.stmts_ty(&def.body, &mut env, Some(id), strict)
    }

    fn stmts_ty(&mut self, stmts: &[LStmt], env: &mut HashMap<String, LTy>, cur_fn: Option<usize>, strict: bool) -> Result<(), String> {
        for s in stmts {
            match s {
                LStmt::Local(names, exprs) => {
                    let mut tys: Vec<LTy> = Vec::new();
                    for (i, e) in exprs.iter().enumerate() {
                        if i + 1 == exprs.len() {
                            tys.extend(self.expr_multi_tys(e, env, strict)?);
                        } else {
                            tys.push(self.expr_ty(e, env, strict)?);
                        }
                    }
                    for (i, n) in names.iter().enumerate() {
                        let t = tys.get(i).cloned().unwrap_or(if exprs.is_empty() { LTy::Unknown } else { LTy::Nil });
                        env.insert(n.clone(), t);
                    }
                }
                LStmt::LocalFunc(n, id) => {
                    env.insert(n.clone(), LTy::Closure(*id));
                    self.infer_func(*id, strict)?;
                }
                LStmt::Assign(ts, vs) => {
                    let mut vts = Vec::new();
                    for v in vs { vts.push(self.expr_ty(v, env, strict)?); }
                    for (i, t) in ts.iter().enumerate() {
                        let vt = vts.get(i).cloned().unwrap_or(LTy::Unknown);
                        match &t.k {
                            LExpr::Ident(n) => {
                                if let Some(slot) = env.get_mut(n) { unify(slot, &vt, t.pos)?; }
                                else if let Some(slot) = self.globals.get_mut(n) { unify(slot, &vt, t.pos)?; }
                                else { self.globals.insert(n.clone(), vt); }
                            }
                            LExpr::Index(base, idx) => {
                                let tb = self.expr_ty(base, env, strict)?;
                                unify_owned(&tb, &LTy::Table, base.pos)?;
                                let tk = self.expr_ty(idx, env, strict)?;
                                if matches!(tk, LTy::Bool | LTy::Table | LTy::Closure(_)) {
                                    return Err(lerr("TYPE", idx.pos.line, idx.pos.col, "table key must be a number or string"));
                                }
                                let _ = vt;
                            }
                            LExpr::Field(base, _) => {
                                let tb = self.expr_ty(base, env, strict)?;
                                unify_owned(&tb, &LTy::Table, base.pos)?;
                                let _ = vt;
                            }
                            _ => return Err(lerr("SYNTAX", t.pos.line, t.pos.col, "invalid assignment target")),
                        }
                    }
                }
                LStmt::Call(e) => { self.expr_ty(e, env, strict)?; }
                LStmt::If(arms, eb) => {
                    for (c, b) in arms {
                        let tc = self.expr_ty(c, env, strict)?;
                        if tc != LTy::Bool && tc != LTy::Unknown && strict {
                            return Err(lerr("TYPE", c.pos.line, c.pos.col, "if condition must be a bool"));
                        }
                        let mut inner = env.clone();
                        self.stmts_ty(b, &mut inner, cur_fn, strict)?;
                    }
                    let mut inner = env.clone();
                    self.stmts_ty(eb, &mut inner, cur_fn, strict)?;
                }
                LStmt::While(c, b) => {
                    let tc = self.expr_ty(c, env, strict)?;
                    if tc != LTy::Bool && tc != LTy::Unknown && strict {
                        return Err(lerr("TYPE", c.pos.line, c.pos.col, "while condition must be a bool"));
                    }
                    let mut inner = env.clone();
                    self.stmts_ty(b, &mut inner, cur_fn, strict)?;
                }
                LStmt::Repeat(b, c) => {
                    let mut inner = env.clone();
                    self.stmts_ty(b, &mut inner, cur_fn, strict)?;
                    let tc = self.expr_ty(c, &inner, strict)?;
                    if tc != LTy::Bool && tc != LTy::Unknown && strict {
                        return Err(lerr("TYPE", c.pos.line, c.pos.col, "repeat condition must be a bool"));
                    }
                }
                LStmt::ForNum(v, a, b, st, body) => {
                    let ta = self.expr_ty(a, env, strict)?;
                    let tb = self.expr_ty(b, env, strict)?;
                    unify_owned(&ta, &LTy::Num, a.pos)?;
                    unify_owned(&tb, &LTy::Num, b.pos)?;
                    if let Some(st) = st {
                        let ts = self.expr_ty(st, env, strict)?;
                        unify_owned(&ts, &LTy::Num, st.pos)?;
                    }
                    let mut inner = env.clone();
                    inner.insert(v.clone(), LTy::Num);
                    self.stmts_ty(body, &mut inner, cur_fn, strict)?;
                }
                LStmt::ForGen(vars, it, body) => {
                    let LExpr::Call(callee, args) = &it.k else {
                        return Err(lerr("UNSUPPORTED_GENERIC_ITER", it.pos.line, it.pos.col, "generic for needs pairs(t) or ipairs(t)"));
                    };
                    let mut ok_iter = false;
                    if let LExpr::Ident(n) = &callee.k {
                        if n == "pairs" || n == "ipairs" {
                            ok_iter = true;
                            if args.len() != 1 {
                                return Err(lerr("ARITY", it.pos.line, it.pos.col, format!("{} takes 1 table", n)));
                            }
                            let tt = self.expr_ty(&args[0], env, strict)?;
                            unify_owned(&tt, &LTy::Table, args[0].pos)?;
                        }
                    }
                    if !ok_iter {
                        return Err(lerr("UNSUPPORTED_GENERIC_ITER", it.pos.line, it.pos.col, "generic for needs pairs(t) or ipairs(t)"));
                    }
                    if vars.len() > 2 {
                        return Err(lerr("UNSUPPORTED_GENERIC_ITER", it.pos.line, it.pos.col, "generic for supports up to two variables"));
                    }
                    let mut inner = env.clone();
                    for v in vars { inner.insert(v.clone(), LTy::Num); }
                    self.stmts_ty(body, &mut inner, cur_fn, strict)?;
                }
                LStmt::Return(exprs) => {
                    if let Some(id) = cur_fn {
                        let mut tys: Vec<LTy> = Vec::new();
                        for (i, e) in exprs.iter().enumerate() {
                            if i + 1 == exprs.len() {
                                tys.extend(self.expr_multi_tys(e, env, strict)?);
                            } else {
                                tys.push(self.expr_ty(e, env, strict)?);
                            }
                        }
                        for (i, t) in tys.iter().enumerate() {
                            if !t.is_runtime() && *t != LTy::Unknown && *t != LTy::Void && strict {
                                return Err(lerr("UNSUPPORTED_RETURN", exprs.get(i).map(|e| e.pos).unwrap_or(Pos { line: 1, col: 1 }).line, exprs.get(i).map(|e| e.pos).unwrap_or(Pos { line: 1, col: 1 }).col, format!("cannot return {} from a Lua function", t.name())));
                            }
                        }
                        if !tys.is_empty() {
                            self.has_ret.insert(id);
                            let slot = self.ret_lists.entry(id).or_default();
                            if slot.len() < tys.len() { slot.resize(tys.len(), LTy::Unknown); }
                            for (i, t) in tys.iter().enumerate() { unify(&mut slot[i], t, exprs[0].pos)?; }
                            if tys.len() == 1 {
                                let r = self.rets.entry(id).or_insert(LTy::Unknown);
                                unify(r, &tys[0], exprs[0].pos)?;
                            }
                        }
                    }
                }
                LStmt::Break => {}
                LStmt::Do(b) => {
                    let mut inner = env.clone();
                    self.stmts_ty(b, &mut inner, cur_fn, strict)?;
                }
            }
        }
        Ok(())
    }

    fn ret_types_of(&self, id: usize) -> Vec<LTy> {
        if let Some(v) = self.ret_lists.get(&id) {
            if !v.is_empty() {
                return v.iter().map(|t| if *t == LTy::Unknown { LTy::Num } else { t.clone() }).collect();
            }
        }
        match self.rets.get(&id).cloned().unwrap_or(LTy::Unknown) {
            LTy::Void => Vec::new(),
            LTy::Unknown => if self.has_ret.contains(&id) { vec![LTy::Num] } else { Vec::new() },
            t => vec![t],
        }
    }
    fn resolve_fn_expr(&self, e: &Expr, env: &HashMap<String, LTy>) -> Option<usize> {
        match &e.k {
            LExpr::Func(id) => Some(*id),
            LExpr::Ident(n) => {
                if let Some(LTy::Closure(id)) = env.get(n) { Some(*id) }
                else { self.funcs_by_name.get(n).copied() }
            }
            _ => None,
        }
    }
    fn expr_multi_tys(&mut self, e: &Expr, env: &HashMap<String, LTy>, strict: bool) -> Result<Vec<LTy>, String> {
        if let LExpr::Call(callee, args) = &e.k {
            let cname = match &callee.k {
                LExpr::Ident(n) => Some(n.clone()),
                LExpr::Field(base, m) => match &base.k {
                    LExpr::Ident(root) => Some(format!("{}.{}", root, m)),
                    _ => None,
                },
                _ => None,
            };
            if let Some(name) = cname {
                if name == "pcall" || name == "xpcall" || name == "assert" || name == "coroutine.resume" {
                    return self.builtin_multi_tys(&name, args, env, strict, e.pos);
                }
                if let Some(id) = self.resolve_fn_expr(callee, env) {
                    let mut ats = Vec::new();
                    for a in args { ats.push(self.expr_ty(a, env, strict)?); }
                    let ps = self.params.entry(id).or_default();
                    if ps.len() < ats.len() {
                        return Err(lerr("ARITY", e.pos.line, e.pos.col, format!("call has {} args, function takes {}", ats.len(), ps.len())));
                    }
                    for (i, at) in ats.iter().enumerate() { unify(&mut ps[i], at, e.pos)?; }
                    let rt = self.ret_types_of(id);
                    if rt.is_empty() { return Ok(vec![LTy::Void]); }
                    return Ok(rt);
                }
            }
        }
        Ok(vec![self.expr_ty(e, env, strict)?])
    }
    fn builtin_multi_tys(&mut self, name: &str, args: &[Expr], env: &HashMap<String, LTy>, strict: bool, pos: Pos) -> Result<Vec<LTy>, String> {
        if name == "coroutine.resume" {
            if args.is_empty() { return Err(lerr("ARITY", pos.line, pos.col, "coroutine.resume needs a coroutine handle")); }
            for a in args { let _ = self.expr_ty(a, env, strict)?; }
            return Ok(vec![LTy::Bool, LTy::Dyn, LTy::Dyn, LTy::Dyn, LTy::Dyn, LTy::Dyn, LTy::Dyn, LTy::Dyn]);
        }
        if name == "assert" {
            if args.is_empty() { return Err(lerr("ARITY", pos.line, pos.col, "assert takes at least 1 arg")); }
            let mut out = Vec::new();
            for a in args { out.push(self.expr_ty(a, env, strict)?); }
            return Ok(out);
        }
        if name == "pcall" {
            if args.is_empty() { return Err(lerr("ARITY", pos.line, pos.col, "pcall needs a function")); }
            let target = self.resolve_fn_expr(&args[0], env);
            let _ = self.expr_ty(&args[0], env, strict)?;
            let mut out = vec![LTy::Bool];
            if let Some(id) = target {
                let mut ats = Vec::new();
                for a in &args[1..] { ats.push(self.expr_ty(a, env, strict)?); }
                let ps = self.params.entry(id).or_default();
                if ps.len() < ats.len() {
                    return Err(lerr("ARITY", pos.line, pos.col, format!("pcall target takes {} args", ps.len())));
                }
                for (i, at) in ats.iter().enumerate() { unify(&mut ps[i], at, pos)?; }
                let rt = self.ret_types_of(id);
                out.extend(rt);
            } else {
                let _ = self.expr_ty(&args[0], env, strict)?;
                for a in &args[1..] { let _ = self.expr_ty(a, env, strict)?; }
                out.push(LTy::Unknown);
            }
            return Ok(out);
        }
        // xpcall(f, handler, ...)
        if args.len() < 2 { return Err(lerr("ARITY", pos.line, pos.col, "xpcall needs f and handler")); }
        let target = self.resolve_fn_expr(&args[0], env);
        let handler = self.resolve_fn_expr(&args[1], env);
        let _ = self.expr_ty(&args[0], env, strict)?;
        let _ = self.expr_ty(&args[1], env, strict)?;
        let Some(hid) = handler else {
            return Err(lerr("UNSUPPORTED_HANDLER", pos.line, pos.col, "xpcall handler must be a plain Lua function"));
        };
        {
            let ps = self.params.entry(hid).or_default();
            if ps.is_empty() {
                return Err(lerr("ARITY", pos.line, pos.col, "xpcall handler must take the error value"));
            }
            unify(&mut ps[0], &LTy::Dyn, pos)?;
        }
        let mut out = vec![LTy::Bool];
        if let Some(id) = target {
            let mut ats = Vec::new();
            for a in &args[2..] { ats.push(self.expr_ty(a, env, strict)?); }
            let ps = self.params.entry(id).or_default();
            if ps.len() < ats.len() {
                return Err(lerr("ARITY", pos.line, pos.col, format!("xpcall target takes {} args", ps.len())));
            }
            for (i, at) in ats.iter().enumerate() { unify(&mut ps[i], at, pos)?; }
        } else {
            let _ = self.expr_ty(&args[0], env, strict)?;
            for a in &args[2..] { let _ = self.expr_ty(a, env, strict)?; }
        }
        let _ = self.expr_ty(&args[1], env, strict)?;
        let trt = target.map(|id| self.ret_types_of(id)).unwrap_or_default();
        let hrt = self.ret_types_of(hid);
        let n = trt.len().max(hrt.len()).max(1);
        for i in 0..n {
            let t = match (trt.get(i), hrt.get(i)) {
                (Some(a), Some(b)) => join_ty(a, b),
                (Some(a), None) => a.clone(),
                (None, Some(b)) => b.clone(),
                (None, None) => LTy::Unknown,
            };
            out.push(t);
        }
        Ok(out)
    }

    fn builtin_ret(&self, name: &str) -> Option<LTy> {
        if matches!(name, "string.upper" | "string.lower" | "string.sub" | "string.rep" | "string.reverse" | "string.format" | "string.char") {
            return Some(LTy::Str);
        }
        if matches!(name, "string.len" | "string.byte") { return Some(LTy::Num); }
        if name == "type" { return Some(LTy::Str); }
        if name.starts_with("math.") { return Some(LTy::Num); }
        None
    }

    fn expr_ty(&mut self, e: &Expr, env: &HashMap<String, LTy>, strict: bool) -> Result<LTy, String> {
        match &e.k {
            LExpr::Num(_) => Ok(LTy::Num),
            LExpr::Bool(_) => Ok(LTy::Bool),
            LExpr::Str(_) => Ok(LTy::Str),
            LExpr::Nil => Ok(LTy::Nil),
            LExpr::Ident(n) => {
                if let Some(t) = env.get(n) { return Ok(t.clone()); }
                if let Some(id) = self.funcs_by_name.get(n) { return Ok(LTy::Closure(*id)); }
                if let Some(t) = self.globals.get(n) { return Ok(t.clone()); }
                if is_known_global_name(n) { return Ok(LTy::Unknown); }
                if strict { return Err(lerr("UNDEFINED", e.pos.line, e.pos.col, format!("undefined name '{}'", n))); }
                self.globals.insert(n.clone(), LTy::Unknown);
                Ok(LTy::Unknown)
            }
            LExpr::Func(id) => {
                if let Some(d) = self.defs.get(id).cloned() {
                    let free = free_vars(&d);
                    let mut caps = Vec::new();
                    for n in free {
                        if let Some(t) = env.get(&n) {
                            caps.push((n, t.clone()));
                        } else if self.globals.contains_key(&n) || self.funcs_by_name.contains_key(&n) || is_known_global_name(&n) {
                            // resolved as global / function / library at use site
                        } else if strict {
                            return Err(lerr("UNDEFINED", e.pos.line, e.pos.col, format!("undefined upvalue '{}'", n)));
                        } else {
                            caps.push((n, LTy::Unknown));
                        }
                    }
                    self.caps.insert(*id, caps);
                }
                Ok(LTy::Closure(*id))
            }
            LExpr::Un(op, x) => {
                let t = self.expr_ty(x, env, strict)?;
                match op.as_str() {
                    "not" => { let _ = t; Ok(LTy::Bool) }
                    "#" => Ok(LTy::Num),
                    "-" => { let _ = t; Ok(LTy::Num) }
                    _ => Err(lerr("UNSUPPORTED_OP", e.pos.line, e.pos.col, format!("unary '{}' is not supported", op))),
                }
            }
            LExpr::Bin(op, a, b) => {
                let ta = self.expr_ty(a, env, strict)?;
                let tb = self.expr_ty(b, env, strict)?;
                match op.as_str() {
                    "+" | "-" | "*" | "/" | "//" | "%" | "^" => {
                        let _ = strict;
                        Ok(if ta == LTy::Unknown || tb == LTy::Unknown { LTy::Unknown }
                           else if ta == LTy::Num && tb == LTy::Num { LTy::Num }
                           else { LTy::Dyn })
                    }
                    "<" | ">" | "<=" | ">=" => {
                        let _ = (ta, tb, strict);
                        Ok(LTy::Bool)
                    }
                    "==" | "~=" => {
                        let _ = (ta, tb, strict);
                        Ok(LTy::Bool)
                    }
                    "and" | "or" => {
                        let _ = (ta, tb, strict);
                        Ok(LTy::Bool)
                    }
                    ".." => {
                        let _ = (ta, tb, strict);
                        Ok(LTy::Str)
                    }
                    _ => Err(lerr("UNSUPPORTED_OP", e.pos.line, e.pos.col, format!("operator '{}' is not supported", op))),
                }
            }
            LExpr::Index(base, idx) => {
                let _tb = self.expr_ty(base, env, strict)?;
                let ti = self.expr_ty(idx, env, strict)?;
                if matches!(ti, LTy::Bool | LTy::Table | LTy::Closure(_)) && strict {
                    return Err(lerr("TYPE", e.pos.line, e.pos.col, format!("table key is {}, want number or string", ti.name())));
                }
                Ok(LTy::Dyn)
            }
            LExpr::Field(base, _) => {
                if let LExpr::Ident(root) = &base.k {
                    if root == "math" { return Ok(LTy::Num); }
                    if root == "string" {
                        return Err(lerr("UNSUPPORTED_CALL", e.pos.line, e.pos.col, "string library members must be called"));
                    }
                }
                let _tb = self.expr_ty(base, env, strict)?;
                Ok(LTy::Dyn)
            }
            LExpr::Table(fields) => {
                for (k, v) in fields {
                    if let Some(k) = k {
                        let tk = self.expr_ty(k, env, strict)?;
                        if tk != LTy::Str && tk != LTy::Num && strict {
                            return Err(lerr("TYPE", k.pos.line, k.pos.col, format!("table key is {}, want number or string", tk.name())));
                        }
                    }
                    let _tv = self.expr_ty(v, env, strict)?;
                }
                Ok(LTy::Table)
            }
            LExpr::Call(callee, args) => {
                let cname = match &callee.k {
                    LExpr::Ident(n) => Some(n.clone()),
                    LExpr::Field(base, m) => match &base.k {
                        LExpr::Ident(root) => Some(format!("{}.{}", root, m)),
                        _ => None,
                    },
                    _ => None,
                };
                let Some(name) = cname else {
                    return Err(lerr("UNSUPPORTED_CALL", e.pos.line, e.pos.col, "call target must be a name or library member"));
                };
                if is_unsupported_global(&name) { return Err(unsupported_err(&name, e.pos)); }
                if name == "coroutine.yield" {
                    for a in args { let _ = self.expr_ty(a, env, strict)?; }
                    return Ok(LTy::Dyn);
                }
                if name == "coroutine.resume" {
                    let ts = self.builtin_multi_tys(&name, args, env, strict, e.pos)?;
                    return Ok(ts.into_iter().next().unwrap_or(LTy::Bool));
                }
                if name == "coroutine.create" || name == "coroutine.wrap" {
                    if args.len() != 1 { return Err(lerr("ARITY", e.pos.line, e.pos.col, format!("{} takes 1 arg", name))); }
                    let Some(id) = self.resolve_fn_expr(&args[0], env) else {
                        return Err(lerr("UNSUPPORTED_COROUTINE_TARGET", e.pos.line, e.pos.col, "coroutine body must be a plain Lua function"));
                    };
                    if name == "coroutine.create" { return Ok(LTy::Num); }
                    return Ok(LTy::Closure(id));
                }
                if name == "coroutine.status" {
                    if args.len() != 1 { return Err(lerr("ARITY", e.pos.line, e.pos.col, "coroutine.status takes 1 arg")); }
                    let _ = self.expr_ty(&args[0], env, strict)?;
                    return Ok(LTy::Dyn);
                }
                if name == "coroutine.isyieldable" {
                    if !args.is_empty() { return Err(lerr("ARITY", e.pos.line, e.pos.col, "coroutine.isyieldable takes no args")); }
                    return Ok(LTy::Bool);
                }
                if name == "coroutine.close" {
                    if args.len() != 1 { return Err(lerr("ARITY", e.pos.line, e.pos.col, "coroutine.close takes 1 arg")); }
                    let _ = self.expr_ty(&args[0], env, strict)?;
                    return Ok(LTy::Bool);
                }
                if name == "error" {
                    if args.is_empty() || args.len() > 2 { return Err(lerr("ARITY", e.pos.line, e.pos.col, "error takes 1 or 2 args")); }
                    for a in args { let _ = self.expr_ty(a, env, strict)?; }
                    return Ok(LTy::Unknown);
                }
                if name == "assert" || name == "pcall" || name == "xpcall" {
                    let ts = self.builtin_multi_tys(&name, args, env, strict, e.pos)?;
                    return Ok(ts.into_iter().next().unwrap_or(LTy::Unknown));
                }
                if name == "setmetatable" {
                    if args.len() != 2 { return Err(lerr("ARITY", e.pos.line, e.pos.col, "setmetatable takes 2 args")); }
                    let t0 = self.expr_ty(&args[0], env, strict)?;
                    for a in &args[1..] { let _ = self.expr_ty(a, env, strict)?; }
                    return Ok(if t0 == LTy::Table { LTy::Table } else { LTy::Dyn });
                }
                if name == "getmetatable" {
                    if args.len() != 1 { return Err(lerr("ARITY", e.pos.line, e.pos.col, "getmetatable takes 1 arg")); }
                    let _ = self.expr_ty(&args[0], env, strict)?;
                    return Ok(LTy::Dyn);
                }
                if name == "rawget" {
                    if args.len() != 2 { return Err(lerr("ARITY", e.pos.line, e.pos.col, "rawget takes 2 args")); }
                    for a in args { let _ = self.expr_ty(a, env, strict)?; }
                    return Ok(LTy::Dyn);
                }
                if name == "rawset" {
                    if args.len() != 3 { return Err(lerr("ARITY", e.pos.line, e.pos.col, "rawset takes 3 args")); }
                    let t0 = self.expr_ty(&args[0], env, strict)?;
                    for a in &args[1..] { let _ = self.expr_ty(a, env, strict)?; }
                    return Ok(if t0 == LTy::Table { LTy::Table } else { LTy::Dyn });
                }
                if name == "print" { return Ok(LTy::Void); }
                if name == "tostring" {
                    if args.len() != 1 { return Err(lerr("ARITY", e.pos.line, e.pos.col, "tostring takes 1 arg")); }
                    let _ = self.expr_ty(&args[0], env, strict)?;
                    return Ok(LTy::Str);
                }
                if let Some(t) = self.builtin_ret(&name) {
                    if name.starts_with("string.") || name == "type" {
                        for a in args { self.expr_ty(a, env, false)?; }
                    } else {
                        for a in args {
                            let at = self.expr_ty(a, env, strict)?;
                            if at != LTy::Num && at != LTy::Unknown && at != LTy::Dyn && strict {
                                return Err(lerr("TYPE", a.pos.line, a.pos.col, "math arguments must be numbers"));
                            }
                        }
                    }
                    return Ok(t);
                }
                if let Some(LTy::Closure(id)) = env.get(&name).cloned() {
                    let mut arg_tys = Vec::new();
                    for a in args { arg_tys.push(self.expr_ty(a, env, strict)?); }
                    let ps = self.params.entry(id).or_default();
                    if ps.len() < args.len() {
                        return Err(lerr("ARITY", e.pos.line, e.pos.col, format!("call '{}' has {} args, function takes {}", name, args.len(), ps.len())));
                    }
                    for (i, at) in arg_tys.iter().enumerate() { unify(&mut ps[i], at, e.pos)?; }
                    let rt = self.rets.get(&id).cloned().unwrap_or(LTy::Unknown);
                    return Ok(if rt == LTy::Unknown { LTy::Num } else { rt });
                }
                if let Some(&id) = self.funcs_by_name.get(&name) {
                    let mut arg_tys = Vec::new();
                    for a in args { arg_tys.push(self.expr_ty(a, env, strict)?); }
                    let ps = self.params.entry(id).or_default();
                    if ps.len() < args.len() {
                        return Err(lerr("ARITY", e.pos.line, e.pos.col, format!("call '{}' has {} args, function takes {}", name, args.len(), ps.len())));
                    }
                    for (i, at) in arg_tys.iter().enumerate() { unify(&mut ps[i], at, e.pos)?; }
                    let rt = self.rets.get(&id).cloned().unwrap_or(LTy::Unknown);
                    return Ok(if rt == LTy::Unknown { LTy::Num } else { rt });
                }
                if env.contains_key(&name) || self.globals.contains_key(&name) {
                    for a in args { let _ = self.expr_ty(a, env, strict)?; }
                    return Ok(LTy::Unknown);
                }
                if strict {
                    Err(lerr("UNDEFINED", e.pos.line, e.pos.col, format!("undefined function '{}'", name)))
                } else {
                    for a in args { self.expr_ty(a, env, false)?; }
                    Ok(LTy::Unknown)
                }
            }
        }
    }
}

fn unify_owned(a: &LTy, want: &LTy, pos: Pos) -> Result<(), String> {
    if *a == LTy::Unknown || a == want { Ok(()) }
    else { Err(lerr("TYPE", pos.line, pos.col, format!("expected {}, got {}", want.name(), a.name()))) }
}

fn unsupported_err(name: &str, pos: Pos) -> String {
    let (code, msg) =     if name == "debug" || name.starts_with("debug.") {
        ("UNSUPPORTED_DEBUG", "the debug library is not in the Lua subset")
    } else if name == "traceback" {
        ("UNSUPPORTED_TRACEBACK", "traceback is not in the Lua subset")
    } else if name == "require" {
        ("UNSUPPORTED_REQUIRE", "require is not in the Lua subset")
    } else if name.starts_with("coroutine") {
        ("UNSUPPORTED_COROUTINE", "coroutines are not in the Lua subset")
    } else if name == "__index" {
        ("UNSUPPORTED_METATABLE", "__index is a table field, not a global")
    } else if name == "io" || name.starts_with("io.") {
        ("UNSUPPORTED_IO", "the io library is not in the Lua subset")
    } else if name == "os" || name.starts_with("os.") {
        ("UNSUPPORTED_OS", "the os library is not in the Lua subset")
    } else {
        ("UNSUPPORTED_FEATURE", "feature is not in the Lua subset")
    };
    lerr(code, pos.line, pos.col, msg)
}

fn is_unsupported_global(name: &str) -> bool {
    name == "debug" || name.starts_with("debug.") || name == "traceback"
        || name == "require"
        || name == "__index"
        || name == "io" || name.starts_with("io.") || name == "os" || name.starts_with("os.")
        || name == "dofile" || name == "load" || name == "loadstring"
}

fn globals_in_body(stmts: &[LStmt]) -> Vec<(String, Pos)> {
    let mut out = Vec::new();
    fn walk_expr(e: &Expr, out: &mut Vec<(String, Pos)>) {
        match &e.k {
            LExpr::Func(_) => {}
            LExpr::Bin(_, a, b) => { walk_expr(a, out); walk_expr(b, out); }
            LExpr::Un(_, a) => walk_expr(a, out),
            LExpr::Call(c, args) => { walk_expr(c, out); for a in args { walk_expr(a, out); } }
            LExpr::Index(a, b) => { walk_expr(a, out); walk_expr(b, out); }
            LExpr::Field(a, _) => walk_expr(a, out),
            LExpr::Table(fs) => for (k, v) in fs { if let Some(k) = k { walk_expr(k, out); } walk_expr(v, out); },
            _ => {}
        }
    }
    fn walk(s: &LStmt, out: &mut Vec<(String, Pos)>) {
        match s {
            LStmt::Local(_, exprs) => for e in exprs { walk_expr(e, out); },
            LStmt::LocalFunc(_, _) => {}
            LStmt::Assign(ts, vs) => {
                for t in ts {
                    if let LExpr::Ident(n) = &t.k { out.push((n.clone(), t.pos)); }
                    else { walk_expr(t, out); }
                }
                for v in vs { walk_expr(v, out); }
            }
            LStmt::Call(e) => walk_expr(e, out),
            LStmt::If(arms, eb) => { for (c, b) in arms { walk_expr(c, out); for s in b { walk(s, out); } } for s in eb { walk(s, out); } }
            LStmt::While(c, b) => { walk_expr(c, out); for s in b { walk(s, out); } }
            LStmt::Repeat(b, c) => { for s in b { walk(s, out); } walk_expr(c, out); }
            LStmt::ForNum(_, a, b, st, body) => { walk_expr(a, out); walk_expr(b, out); if let Some(st) = st { walk_expr(st, out); } for s in body { walk(s, out); } }
            LStmt::ForGen(_, it, body) => { walk_expr(it, out); for s in body { walk(s, out); } }
            LStmt::Return(exprs) => for e in exprs { walk_expr(e, out); },
            LStmt::Break => {}
            LStmt::Do(b) => for s in b { walk(s, out); },
        }
    }
    for s in stmts { walk(s, &mut out); }
    out
}

fn free_vars(def: &FuncDef) -> Vec<String> {
    let mut bound: HashSet<String> = def.params.iter().cloned().collect();
    let mut free = Vec::new();
    let mut seen = HashSet::new();
    fn use_name(n: &str, bound: &HashSet<String>, free: &mut Vec<String>, seen: &mut HashSet<String>) {
        if !bound.contains(n) && seen.insert(n.to_string()) { free.push(n.to_string()); }
    }
    fn walk_expr(e: &Expr, bound: &HashSet<String>, free: &mut Vec<String>, seen: &mut HashSet<String>) {
        match &e.k {
            LExpr::Ident(n) => use_name(n, bound, free, seen),
            LExpr::Bin(_, a, b) => { walk_expr(a, bound, free, seen); walk_expr(b, bound, free, seen); }
            LExpr::Un(_, a) => walk_expr(a, bound, free, seen),
            LExpr::Call(c, args) => { walk_expr(c, bound, free, seen); for a in args { walk_expr(a, bound, free, seen); } }
            LExpr::Index(a, b) => { walk_expr(a, bound, free, seen); walk_expr(b, bound, free, seen); }
            LExpr::Field(a, _) => walk_expr(a, bound, free, seen),
            LExpr::Table(fs) => for (k, v) in fs { if let Some(k) = k { walk_expr(k, bound, free, seen); } walk_expr(v, bound, free, seen); },
            LExpr::Func(_) => {}
            _ => {}
        }
    }
    fn walk_stmts(stmts: &[LStmt], bound: &mut HashSet<String>, free: &mut Vec<String>, seen: &mut HashSet<String>) {
        for s in stmts {
            match s {
                LStmt::Local(names, exprs) => {
                    for e in exprs { walk_expr(e, bound, free, seen); }
                    for n in names { bound.insert(n.clone()); }
                }
                LStmt::LocalFunc(n, _) => { bound.insert(n.clone()); }
                LStmt::Assign(ts, vs) => {
                    for t in ts {
                        match &t.k {
                            LExpr::Ident(n) => use_name(n, bound, free, seen),
                            _ => walk_expr(t, bound, free, seen),
                        }
                    }
                    for v in vs { walk_expr(v, bound, free, seen); }
                }
                LStmt::Call(e) => walk_expr(e, bound, free, seen),
                LStmt::If(arms, eb) => {
                    for (c, b) in arms { walk_expr(c, bound, free, seen); let mut inner = bound.clone(); walk_stmts(b, &mut inner, free, seen); }
                    let mut inner = bound.clone(); walk_stmts(eb, &mut inner, free, seen);
                }
                LStmt::While(c, b) => { walk_expr(c, bound, free, seen); let mut inner = bound.clone(); walk_stmts(b, &mut inner, free, seen); }
                LStmt::Repeat(b, c) => { let mut inner = bound.clone(); walk_stmts(b, &mut inner, free, seen); walk_expr(c, &inner, free, seen); }
                LStmt::ForNum(_, a, b, st, body) => {
                    walk_expr(a, bound, free, seen); walk_expr(b, bound, free, seen);
                    if let Some(st) = st { walk_expr(st, bound, free, seen); }
                    let mut inner = bound.clone(); walk_stmts(body, &mut inner, free, seen);
                }
                LStmt::ForGen(vars, it, body) => {
                    walk_expr(it, bound, free, seen);
                    let mut inner = bound.clone(); for v in vars { inner.insert(v.clone()); }
                    walk_stmts(body, &mut inner, free, seen);
                }
                LStmt::Return(exprs) => for e in exprs { walk_expr(e, bound, free, seen); },
                LStmt::Break => {}
                LStmt::Do(b) => { let mut inner = bound.clone(); walk_stmts(b, &mut inner, free, seen); }
            }
        }
    }
    walk_stmts(&def.body, &mut bound, &mut free, &mut seen);
    free
}

fn call_field_name(callee: &Expr) -> Option<String> {
    match &callee.k {
        LExpr::Ident(n) => Some(n.clone()),
        LExpr::Field(base, m) => match &base.k {
            LExpr::Ident(root) => Some(format!("{}.{}", root, m)),
            _ => None,
        },
        _ => None,
    }
}
fn is_yield_expr(e: &Expr) -> bool {
    matches!(&e.k, LExpr::Call(c, _) if call_field_name(c).as_deref() == Some("coroutine.yield"))
}
fn yield_site_err(pos: Pos) -> String {
    lerr("UNSUPPORTED_YIELD_SITE", pos.line, pos.col, "yield is only allowed as a statement, not inside an expression")
}
fn scan_nested_yield(e: &Expr) -> Result<(), String> {
    if is_yield_expr(e) { return Err(yield_site_err(e.pos)); }
    match &e.k {
        LExpr::Bin(_, a, b) | LExpr::Index(a, b) => { scan_nested_yield(a)?; scan_nested_yield(b)?; }
        LExpr::Un(_, a) | LExpr::Field(a, _) => scan_nested_yield(a)?,
        LExpr::Call(c, args) => {
            scan_nested_yield(c)?;
            for a in args { scan_nested_yield(a)?; }
        }
        LExpr::Table(fs) => {
            for (k, v) in fs {
                if let Some(k) = k { scan_nested_yield(k)?; }
                scan_nested_yield(v)?;
            }
        }
        _ => {}
    }
    Ok(())
}
fn validate_yield_expr(e: &Expr) -> Result<(), String> {
    if is_yield_expr(e) {
        if let LExpr::Call(_, args) = &e.k {
            for a in args { scan_nested_yield(a)?; }
        }
        return Ok(());
    }
    scan_nested_yield(e)
}
fn validate_yields_stmts(stmts: &[LStmt]) -> Result<(), String> {
    for s in stmts {
        match s {
            LStmt::Local(_, exprs) => {
                if exprs.len() == 1 && is_yield_expr(&exprs[0]) { validate_yield_expr(&exprs[0])?; }
                else { for e in exprs { scan_nested_yield(e)?; } }
            }
            LStmt::LocalFunc(_, _) => {}
            LStmt::Assign(ts, vs) => {
                if vs.len() == 1 && is_yield_expr(&vs[0]) {
                    for t in ts { if !matches!(t.k, LExpr::Ident(_)) { return Err(yield_site_err(vs[0].pos)); } }
                    validate_yield_expr(&vs[0])?;
                } else {
                    for t in ts { scan_nested_yield(t)?; }
                    for v in vs { scan_nested_yield(v)?; }
                }
            }
            LStmt::Call(e) => {
                if is_yield_expr(e) { validate_yield_expr(e)?; } else { scan_nested_yield(e)?; }
            }
            LStmt::If(arms, eb) => {
                for (c, b) in arms { scan_nested_yield(c)?; validate_yields_stmts(b)?; }
                validate_yields_stmts(eb)?;
            }
            LStmt::While(c, b) => { scan_nested_yield(c)?; validate_yields_stmts(b)?; }
            LStmt::Repeat(b, c) => { validate_yields_stmts(b)?; scan_nested_yield(c)?; }
            LStmt::ForNum(_, a, b, st, body) => {
                scan_nested_yield(a)?; scan_nested_yield(b)?;
                if let Some(x) = st { scan_nested_yield(x)?; }
                validate_yields_stmts(body)?;
            }
            LStmt::ForGen(_, it, body) => { scan_nested_yield(it)?; validate_yields_stmts(body)?; }
            LStmt::Return(es) => { for e in es { scan_nested_yield(e)?; } }
            LStmt::Do(b) => validate_yields_stmts(b)?,
            LStmt::Break => {}
        }
    }
    Ok(())
}
fn validate_yields(prog: &LuaProgram) -> Result<(), String> {
    validate_yields_stmts(&prog.main)?;
    for f in &prog.funcs { validate_yields_stmts(&f.body)?; }
    Ok(())
}

pub fn coro_targets(prog: &LuaProgram) -> HashSet<usize> {
    let mut fbn: HashMap<String, usize> = HashMap::new();
    for f in &prog.funcs { if let Some(n) = &f.name { fbn.insert(n.clone(), f.id); } }
    let mut aliases: HashMap<String, usize> = HashMap::new();
    let mut out: HashSet<usize> = HashSet::new();
    fn resolve(e: &Expr, aliases: &HashMap<String, usize>, fbn: &HashMap<String, usize>) -> Option<usize> {
        match &e.k {
            LExpr::Func(id) => Some(*id),
            LExpr::Ident(n) => fbn.get(n).copied().or_else(|| aliases.get(n).copied()),
            _ => None,
        }
    }
    fn walk_expr(e: &Expr, aliases: &HashMap<String, usize>, fbn: &HashMap<String, usize>, out: &mut HashSet<usize>) {
        match &e.k {
            LExpr::Call(c, args) => {
                if let Some(n) = call_field_name(c) {
                    if n == "coroutine.create" || n == "coroutine.wrap" {
                        if let Some(a) = args.first() { if let Some(id) = resolve(a, aliases, fbn) { out.insert(id); } }
                    }
                }
                walk_expr(c, aliases, fbn, out);
                for a in args { walk_expr(a, aliases, fbn, out); }
            }
            LExpr::Bin(_, a, b) | LExpr::Index(a, b) => { walk_expr(a, aliases, fbn, out); walk_expr(b, aliases, fbn, out); }
            LExpr::Un(_, a) | LExpr::Field(a, _) => walk_expr(a, aliases, fbn, out),
            LExpr::Table(fs) => for (k, v) in fs { if let Some(k) = k { walk_expr(k, aliases, fbn, out); } walk_expr(v, aliases, fbn, out); },
            _ => {}
        }
    }
    fn walk_stmts(stmts: &[LStmt], aliases: &mut HashMap<String, usize>, fbn: &HashMap<String, usize>, out: &mut HashSet<usize>) {
        for s in stmts {
            match s {
                LStmt::Local(names, exprs) => {
                    for (i, n) in names.iter().enumerate() {
                        if let Some(e) = exprs.get(i) { if let Some(id) = resolve(e, aliases, fbn) { aliases.insert(n.clone(), id); } }
                    }
                    for e in exprs { walk_expr(e, aliases, fbn, out); }
                }
                LStmt::LocalFunc(n, id) => { aliases.insert(n.clone(), *id); }
                LStmt::Assign(ts, vs) => {
                    for (i, t) in ts.iter().enumerate() {
                        if let Some(v) = vs.get(i) {
                            if let LExpr::Ident(n) = &t.k { if let Some(id) = resolve(v, aliases, fbn) { aliases.insert(n.clone(), id); } }
                        }
                        walk_expr(t, aliases, fbn, out);
                    }
                    for v in vs { walk_expr(v, aliases, fbn, out); }
                }
                LStmt::Call(e) => walk_expr(e, aliases, fbn, out),
                LStmt::If(arms, eb) => {
                    for (c, b) in arms { walk_expr(c, aliases, fbn, out); walk_stmts(b, aliases, fbn, out); }
                    walk_stmts(eb, aliases, fbn, out);
                }
                LStmt::While(c, b) => { walk_expr(c, aliases, fbn, out); walk_stmts(b, aliases, fbn, out); }
                LStmt::Repeat(b, c) => { walk_stmts(b, aliases, fbn, out); walk_expr(c, aliases, fbn, out); }
                LStmt::ForNum(_, a, b, st, body) => {
                    walk_expr(a, aliases, fbn, out); walk_expr(b, aliases, fbn, out);
                    if let Some(x) = st { walk_expr(x, aliases, fbn, out); }
                    walk_stmts(body, aliases, fbn, out);
                }
                LStmt::ForGen(_, it, body) => { walk_expr(it, aliases, fbn, out); walk_stmts(body, aliases, fbn, out); }
                LStmt::Return(es) => for e in es { walk_expr(e, aliases, fbn, out); },
                LStmt::Do(b) => walk_stmts(b, aliases, fbn, out),
                LStmt::Break => {}
            }
        }
    }
    // Function aliases anywhere are known from funcs_by_name; do two passes for local aliases.
    for _ in 0..2 {
        walk_stmts(&prog.main, &mut aliases, &fbn, &mut out);
        for f in &prog.funcs { walk_stmts(&f.body, &mut aliases, &fbn, &mut out); }
    }
    out
}

pub fn infer(prog: &LuaProgram) -> Result<Types, String> {
    validate_yields(prog)?;
    let mut t = Types::new(prog);
    for _ in 0..20 {
        for f in &prog.funcs { t.infer_func(f.id, false)?; }
        let mut env = HashMap::new();
        t.stmts_ty(&prog.main, &mut env, None, false)?;
    }
    for f in &prog.funcs {
        for p in t.params.entry(f.id).or_default().iter_mut() {
            if *p == LTy::Unknown { *p = LTy::Num; }
        }
        let rl = t.ret_lists.entry(f.id).or_default();
        for x in rl.iter_mut() { if *x == LTy::Unknown { *x = LTy::Num; } }
        if rl.len() == 1 { t.rets.insert(f.id, rl[0].clone()); }
        let r = t.rets.entry(f.id).or_insert(LTy::Unknown);
        if *r == LTy::Unknown {
            *r = if t.has_ret.contains(&f.id) { LTy::Num } else { LTy::Void };
        }
    }
    for v in t.globals.values_mut() {
        if *v == LTy::Unknown { *v = LTy::Num; }
    }
    for caps in t.caps.values_mut() {
        for (_, ty) in caps.iter_mut() {
            if *ty == LTy::Unknown { *ty = LTy::Num; }
        }
    }
    // Strict validation pass with resolved types.
    for f in &prog.funcs { t.infer_func(f.id, true)?; }
    let mut env = HashMap::new();
    t.stmts_ty(&prog.main, &mut env, None, true)?;
    Ok(t)
}
