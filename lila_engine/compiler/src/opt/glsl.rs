//! opt/glsl.rs — Slice 4: the GLSL subset compiler for liblila_dom.
//!
//! A GLSL vertex or fragment shader in the deterministic subset lowers
//! MECHANICALLY to two artifacts from ONE typed AST:
//!
//!   * a Mosaic style node program (a compact float word table evaluated by
//!     runtime/src/dom_webgl.zig), and
//!   * a WGSL module validated by naga before success.
//!
//! The subset is deliberately small and loud: unsupported constructs fail
//! with a named `E_GLSL_*` diagnostic, never a silent guess.

use std::collections::HashMap;
use std::fmt::Write as _;

pub const E_SYNTAX: &str = "E_GLSL_SYNTAX";
pub const E_UNSUPPORTED: &str = "E_GLSL_UNSUPPORTED";
pub const E_TYPE: &str = "E_GLSL_TYPE";
pub const E_STAGE: &str = "E_GLSL_STAGE";
pub const E_WGSL: &str = "E_GLSL_WGSL";

pub const NODE_MAGIC: f32 = 7.0;
pub const NODE_HEADER: u32 = 16;
pub const NODE_WORDS: u32 = 6;

// node ops (mirrored by runtime/src/dom_webgl.zig)
pub const OP_CONST1: f32 = 0.0;
pub const OP_UCOMP: f32 = 1.0;
pub const OP_ATTRIB: f32 = 2.0;
pub const OP_VARYING: f32 = 3.0;
pub const OP_ADD: f32 = 4.0;
pub const OP_SUB: f32 = 5.0;
pub const OP_MUL: f32 = 6.0;
pub const OP_DIV: f32 = 7.0;
pub const OP_NEG: f32 = 8.0;
pub const OP_DOT: f32 = 9.0;
pub const OP_NORMALIZE: f32 = 10.0;
pub const OP_LENGTH: f32 = 11.0;
pub const OP_MAX: f32 = 12.0;
pub const OP_MIN: f32 = 13.0;
pub const OP_CLAMP: f32 = 14.0;
pub const OP_MIX: f32 = 15.0;
pub const OP_SIN: f32 = 16.0;
pub const OP_COS: f32 = 17.0;
pub const OP_ABS: f32 = 18.0;
pub const OP_POW: f32 = 19.0;
pub const OP_SQRT: f32 = 20.0;
pub const OP_FLOOR: f32 = 21.0;
pub const OP_CEIL: f32 = 22.0;
pub const OP_COMP: f32 = 23.0;
pub const OP_VEC2: f32 = 24.0;
pub const OP_VEC3: f32 = 25.0;
pub const OP_VEC4: f32 = 26.0;
pub const OP_FRAGCOORD: f32 = 27.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stage {
    Vertex,
    Fragment,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ty {
    Float,
    Vec2,
    Vec3,
    Vec4,
    Mat4,
    Void,
}

impl Ty {
    fn name(self) -> &'static str {
        match self {
            Ty::Float => "float",
            Ty::Vec2 => "vec2",
            Ty::Vec3 => "vec3",
            Ty::Vec4 => "vec4",
            Ty::Mat4 => "mat4",
            Ty::Void => "void",
        }
    }
    fn wgsl(self) -> &'static str {
        match self {
            Ty::Float => "f32",
            Ty::Vec2 => "vec2<f32>",
            Ty::Vec3 => "vec3<f32>",
            Ty::Vec4 => "vec4<f32>",
            Ty::Mat4 => "mat4x4<f32>",
            Ty::Void => "void",
        }
    }
    fn lanes(self) -> usize {
        match self {
            Ty::Float => 1,
            Ty::Vec2 => 2,
            Ty::Vec3 => 3,
            Ty::Vec4 => 4,
            _ => 0,
        }
    }
}

/// Shared name -> slot registry across a cart's shaders. Resource slots are
/// global across programs so getAttribLocation/getUniformLocation return
/// stable small integers.
#[derive(Debug, Clone, Default)]
pub struct SlotRegistry {
    pub uniforms: Vec<(String, Ty)>,
    pub attributes: Vec<String>,
    pub varyings: Vec<String>,
}

impl SlotRegistry {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn uniform_slot(&mut self, name: &str, ty: Ty) -> Result<u8, String> {
        if let Some((_, t)) = self.uniforms.iter().find(|(n, _)| n == name) {
            if *t != ty {
                return Err(format!("{}: uniform '{}' redeclared with type {} (was {})", E_TYPE, name, ty.name(), t.name()));
            }
            return Ok(self.uniforms.iter().position(|(n, _)| n == name).unwrap() as u8);
        }
        if self.uniforms.len() >= 32 {
            return Err(format!("{}: more than 32 uniforms in one cart", E_UNSUPPORTED));
        }
        let id = self.uniforms.len() as u8;
        self.uniforms.push((name.to_string(), ty));
        Ok(id)
    }
    pub fn attr_slot(&mut self, name: &str) -> Result<u8, String> {
        if let Some(i) = self.attributes.iter().position(|n| n == name) {
            return Ok(i as u8);
        }
        if self.attributes.len() >= 8 {
            return Err(format!("{}: more than 8 vertex attributes", E_UNSUPPORTED));
        }
        let id = self.attributes.len() as u8;
        self.attributes.push(name.to_string());
        Ok(id)
    }
    pub fn varying_slot(&mut self, name: &str) -> Result<u8, String> {
        if let Some(i) = self.varyings.iter().position(|n| n == name) {
            return Ok(i as u8);
        }
        if self.varyings.len() >= 8 {
            return Err(format!("{}: more than 8 varyings", E_UNSUPPORTED));
        }
        let id = self.varyings.len() as u8;
        self.varyings.push(name.to_string());
        Ok(id)
    }
}

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    Ident(String),
    Num(f32),
    Punct(String),
}

fn lex(src: &str) -> Result<Vec<Tok>, String> {
    let b = src.as_bytes();
    let mut i = 0usize;
    let mut out = Vec::new();
    while i < b.len() {
        let c = b[i] as char;
        if c.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        if c == '/' && i + 1 < b.len() && b[i + 1] == b'/' {
            while i < b.len() && b[i] != b'\n' { i += 1; }
            continue;
        }
        if c == '/' && i + 1 < b.len() && b[i + 1] == b'*' {
            i += 2;
            let mut closed = false;
            while i + 1 < b.len() {
                if b[i] == b'*' && b[i + 1] == b'/' { i += 2; closed = true; break; }
                i += 1;
            }
            if !closed { return Err(format!("{}: unterminated block comment", E_SYNTAX)); }
            continue;
        }
        if c == '#' {
            return Err(format!("{}: preprocessor directives are outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        if c.is_ascii_alphabetic() || c == '_' {
            let st = i;
            i += 1;
            while i < b.len() && ((b[i] as char).is_ascii_alphanumeric() || b[i] == b'_') { i += 1; }
            out.push(Tok::Ident(src[st..i].to_string()));
            continue;
        }
        if c.is_ascii_digit() || (c == '.' && i + 1 < b.len() && (b[i + 1] as char).is_ascii_digit()) {
            let st = i;
            if c == '.' { i += 1; }
            while i < b.len() && (b[i] as char).is_ascii_digit() { i += 1; }
            if i < b.len() && b[i] == b'.' {
                i += 1;
                while i < b.len() && (b[i] as char).is_ascii_digit() { i += 1; }
            }
            if i < b.len() && (b[i] == b'e' || b[i] == b'E') {
                i += 1;
                if i < b.len() && (b[i] == b'+' || b[i] == b'-') { i += 1; }
                while i < b.len() && (b[i] as char).is_ascii_digit() { i += 1; }
            }
            let s = &src[st..i];
            let v: f32 = s.parse().map_err(|_| format!("{}: bad numeric literal '{}'", E_SYNTAX, s))?;
            if i < b.len() && ((b[i] as char).is_ascii_alphabetic() || b[i] == b'_') {
                return Err(format!("{}: numeric suffix in '{}' is not supported", E_UNSUPPORTED, s));
            }
            out.push(Tok::Num(v));
            continue;
        }
        if i + 1 < b.len() {
            let two = &src[i..i + 2];
            if matches!(two, "&&" | "||" | "==" | "!=" | "<=" | ">=" | "+=" | "-=" | "*=" | "/=") {
                out.push(Tok::Punct(two.to_string()));
                i += 2;
                continue;
            }
        }
        if "+-*/(){};,.?:=<>[]".contains(c) {
            out.push(Tok::Punct(c.to_string()));
            i += 1;
            continue;
        }
        return Err(format!("{}: unexpected character '{}'", E_SYNTAX, c));
    }
    Ok(out)
}

#[derive(Debug, Clone)]
enum Expr {
    Lit(f32),
    Var(String),
    Swizzle(Box<Expr>, String),
    UnaryNeg(Box<Expr>),
    Bin(String, Box<Expr>, Box<Expr>),
    Call(String, Vec<Expr>),
}

#[derive(Debug, Clone)]
enum Stmt {
    Decl(Ty, String, Expr),
    Assign(String, Expr),
    Return,
}

#[derive(Debug, Clone)]
struct Decl {
    ty: Ty,
    name: String,
}

struct Parsed {
    stage: Stage,
    uniforms: Vec<Decl>,
    attributes: Vec<Decl>,
    varyings: Vec<Decl>,
    stmts: Vec<Stmt>,
}

struct P {
    t: Vec<Tok>,
    i: usize,
}

impl P {
    fn peek(&self) -> Option<&Tok> { self.t.get(self.i) }
    fn bump(&mut self) -> Option<Tok> {
        let x = self.t.get(self.i).cloned();
        if x.is_some() { self.i += 1; }
        x
    }
    fn is_ident(&self, s: &str) -> bool {
        matches!(self.peek(), Some(Tok::Ident(k)) if k == s)
    }
    fn is_punct(&self, s: &str) -> bool {
        matches!(self.peek(), Some(Tok::Punct(k)) if k == s)
    }
    fn eat_punct(&mut self, s: &str) -> bool {
        if self.is_punct(s) { self.i += 1; true } else { false }
    }
    fn expect_punct(&mut self, s: &str) -> Result<(), String> {
        if self.eat_punct(s) { Ok(()) } else { Err(format!("{}: expected '{}'", E_SYNTAX, s)) }
    }
    fn ident(&mut self) -> Result<String, String> {
        match self.bump() {
            Some(Tok::Ident(s)) => Ok(s),
            _ => Err(format!("{}: expected identifier", E_SYNTAX)),
        }
    }
    fn ty(&mut self) -> Result<Ty, String> {
        let name = self.ident()?;
        match name.as_str() {
            "float" => Ok(Ty::Float),
            "vec2" => Ok(Ty::Vec2),
            "vec3" => Ok(Ty::Vec3),
            "vec4" => Ok(Ty::Vec4),
            "mat4" => Ok(Ty::Mat4),
            "void" => Ok(Ty::Void),
            other => Err(format!("{}: type '{}' is not in the LILA GLSL subset (float/vec2/vec3/vec4/mat4)", E_UNSUPPORTED, other)),
        }
    }
    fn primitive_expr(&mut self) -> Result<Expr, String> {
        let tok = self.bump().ok_or_else(|| format!("{}: unexpected end of shader", E_SYNTAX))?;
        match tok {
            Tok::Num(v) => Ok(Expr::Lit(v)),
            Tok::Ident(s) => {
                if self.eat_punct("(") {
                    let mut args = Vec::new();
                    if !self.eat_punct(")") {
                        loop {
                            args.push(self.expr(0)?);
                            if self.eat_punct(")") { break; }
                            self.expect_punct(",")?;
                        }
                    }
                    Ok(Expr::Call(s, args))
                } else {
                    Ok(Expr::Var(s))
                }
            }
            Tok::Punct(p) if p == "(" => {
                let e = self.expr(0)?;
                self.expect_punct(")")?;
                Ok(e)
            }
            Tok::Punct(p) if p == "-" => Ok(Expr::UnaryNeg(Box::new(self.expr(7)?))),
            Tok::Punct(p) if p == "+" => self.expr(7),
            Tok::Punct(p) if p == "!" => Err(format!("{}: logical not is outside the LILA GLSL subset", E_UNSUPPORTED)),
            other => Err(format!("{}: unexpected token {:?} in expression", E_SYNTAX, other)),
        }
    }
    fn postfix(&mut self) -> Result<Expr, String> {
        let mut e = self.primitive_expr()?;
        while self.eat_punct(".") {
            let sw = match self.bump() {
                Some(Tok::Ident(s)) => s,
                _ => return Err(format!("{}: expected swizzle after '.'", E_SYNTAX)),
            };
            if sw.len() < 1 || sw.len() > 4 || !sw.chars().all(|c| "xyzwrgbastpq".contains(c)) {
                return Err(format!("{}: bad swizzle '.{}'", E_SYNTAX, sw));
            }
            e = Expr::Swizzle(Box::new(e), sw);
        }
        if self.is_punct("++") || self.is_punct("--") {
            return Err(format!("{}: increment/decrement is outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        Ok(e)
    }
    fn expr(&mut self, min_prec: u8) -> Result<Expr, String> {
        let mut lhs = self.postfix()?;
        loop {
            let op = match self.peek() {
                Some(Tok::Punct(p)) => p.clone(),
                _ => break,
            };
            let prec = match op.as_str() {
                "||" => 1, "&&" => 2,
                "==" | "!=" => 3,
                "<" | ">" | "<=" | ">=" => 4,
                "+" | "-" => 5,
                "*" | "/" => 6,
                _ => 0,
            };
            if prec == 0 || prec <= min_prec {
                if op == "?" && min_prec == 0 {
                    self.bump();
                    let a = self.expr(0)?;
                    self.expect_punct(":")?;
                    let b = self.expr(0)?;
                    lhs = Expr::Call("__ternary".into(), vec![lhs, a, b]);
                    continue;
                }
                break;
            }
            self.bump();
            let rhs = self.expr(prec)?;
            lhs = Expr::Bin(op, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }
    fn parse(&mut self, want: Option<Stage>) -> Result<Parsed, String> {
        let mut uniforms = Vec::new();
        let mut attributes = Vec::new();
        let mut varyings = Vec::new();
        let mut stmts = Vec::new();
        let mut saw_main = false;
        let mut last = String::new();
        while let Some(tok) = self.peek().cloned() {
            match tok {
                Tok::Punct(p) if p == ";" => { self.i += 1; continue; }
                Tok::Ident(k) if k == "precision" => {
                    self.i += 1;
                    if matches!(self.bump(), Some(Tok::Ident(_))) {}
                    let _ = self.ty()?;
                    self.expect_punct(";")?;
                    continue;
                }
                Tok::Ident(k) if k == "uniform" || k == "attribute" || k == "varying" => {
                    self.i += 1;
                    let ty = self.ty()?;
                    if ty == Ty::Void { return Err(format!("{}: declaration cannot be void", E_TYPE)); }
                    let name = self.ident()?;
                    self.expect_punct(";")?;
                    let d = Decl { ty, name };
                    match k.as_str() {
                        "uniform" => uniforms.push(d),
                        "attribute" => attributes.push(d),
                        _ => varyings.push(d),
                    }
                    continue;
                }
                Tok::Ident(k) if k == "const" => {
                    return Err(format!("{}: global const declarations are outside the LILA GLSL subset", E_UNSUPPORTED));
                }
                Tok::Ident(k) if k == "void" => {
                    self.i += 1;
                    let fname = self.ident()?;
                    if fname != "main" {
                        return Err(format!("{}: only main() is supported (found {})", E_UNSUPPORTED, fname));
                    }
                    self.expect_punct("(")?;
                    if !self.eat_punct(")") {
                        return Err(format!("{}: main() takes no parameters", E_UNSUPPORTED));
                    }
                    self.expect_punct("{")?;
                    while !self.eat_punct("}") {
                        if self.peek().is_none() { return Err(format!("{}: unterminated main()", E_SYNTAX)); }
                        if let Some(s) = self.stmt(&mut stmts)? { let _ = s; }
                    }
                    saw_main = true;
                    if let Some(elf) = want {}
                    last = "main".into();
                    continue;
                }
                other => return Err(format!("{}: top-level construct {:?} is not in the LILA GLSL subset", E_UNSUPPORTED, other)),
            }
        }
        if !saw_main { return Err(format!("{}: shader has no void main()", E_SYNTAX)); }
        let _ = last;
        let uses_pos = has_var(&stmts, "gl_Position");
        let uses_frag = has_var(&stmts, "gl_FragColor");
        let stage = match want {
            Some(s) => {
                match s {
                    Stage::Vertex if uses_frag => return Err(format!("{}: vertex shader writes gl_FragColor", E_STAGE)),
                    Stage::Fragment if uses_pos => return Err(format!("{}: fragment shader writes gl_Position", E_STAGE)),
                    _ => s,
                }
            }
            None => {
                if uses_pos && !uses_frag { Stage::Vertex }
                else if uses_frag && !uses_pos { Stage::Fragment }
                else { return Err(format!("{}: cannot infer stage (need exactly one of gl_Position / gl_FragColor)", E_STAGE)); }
            }
        };
        if stage == Stage::Vertex {
            if !uses_pos { return Err(format!("{}: vertex shader must assign gl_Position", E_STAGE)); }
            if !uniforms.is_empty() || !attributes.is_empty() || !varyings.is_empty() {}
        } else if !uses_frag {
            return Err(format!("{}: fragment shader must assign gl_FragColor", E_STAGE));
        }
        Ok(Parsed { stage, uniforms, attributes, varyings, stmts })
    }
    fn stmt(&mut self, out: &mut Vec<Stmt>) -> Result<Option<()>, String> {
        if self.is_ident("if") || self.is_ident("for") || self.is_ident("while") || self.is_ident("switch") || self.is_ident("do") {
            let k = match self.bump() { Some(Tok::Ident(s)) => s, _ => unreachable!() };
            return Err(format!("{}: '{}' control flow is outside the LILA GLSL subset", E_UNSUPPORTED, k));
        }
        if self.is_ident("discard") {
            return Err(format!("{}: discard is outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        if self.is_ident("return") {
            self.i += 1;
            if self.eat_punct(";") {
                out.push(Stmt::Return);
                return Ok(None);
            }
            return Err(format!("{}: return with a value is outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        if self.is_ident("const") {
            self.i += 1;
        }
        // local declaration if starts with a known type
        let maybe_ty = match self.peek() {
            Some(Tok::Ident(k)) if matches!(k.as_str(), "float" | "vec2" | "vec3" | "vec4" | "mat4") => true,
            _ => false,
        };
        if maybe_ty {
            let ty = self.ty()?;
            let name = self.ident()?;
            if !self.eat_punct("=") {
                return Err(format!("{}: local '{}' needs an initializer (LILA GLSL is SSA-style)", E_SYNTAX, name));
            }
            let e = self.expr(0)?;
            self.expect_punct(";")?;
            out.push(Stmt::Decl(ty, name, e));
            return Ok(None);
        }
        // assignment: name [.swizzle]? = expr ;
        let name = match self.bump() {
            Some(Tok::Ident(s)) => s,
            other => return Err(format!("{}: unsupported statement starting with {:?}", E_UNSUPPORTED, other)),
        };
        if self.is_punct("(") {
            return Err(format!("{}: function call statements are outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        let op: &'static str = match self.peek() {
            Some(Tok::Punct(p)) if p == "=" => { self.i += 1; "=" }
            Some(Tok::Punct(p)) if p == "+=" => { self.i += 1; "+=" }
            Some(Tok::Punct(p)) if p == "-=" => { self.i += 1; "-=" }
            Some(Tok::Punct(p)) if p == "*=" => { self.i += 1; "*=" }
            Some(Tok::Punct(p)) if p == "/=" => { self.i += 1; "/=" }
            _ => return Err(format!("{}: only assignments are supported in main()", E_UNSUPPORTED)),
        };
        let mut rhs = self.expr(0)?;
        if op != "=" {
            let bop = &op[0..1];
            rhs = Expr::Bin(bop.to_string(), Box::new(Expr::Var(name.clone())), Box::new(rhs));
        }
        self.expect_punct(";")?;
        if self.is_punct("[") { return Err(format!("{}: arrays are outside the LILA GLSL subset", E_UNSUPPORTED)); }
        out.push(Stmt::Assign(name, rhs));
        Ok(None)
    }
}

fn has_var(stmts: &[Stmt], name: &str) -> bool {
    stmts.iter().any(|s| match s {
        Stmt::Assign(n, e) => n == name || expr_has_var(e, name),
        Stmt::Decl(_, _, e) => expr_has_var(e, name),
        Stmt::Return => false,
    })
}
fn expr_has_var(e: &Expr, name: &str) -> bool {
    match e {
        Expr::Var(v) => v == name,
        Expr::Swizzle(a, _) | Expr::UnaryNeg(a) => expr_has_var(a, name),
        Expr::Bin(_, a, b) => expr_has_var(a, name) || expr_has_var(b, name),
        Expr::Call(_, a) => a.iter().any(|x| expr_has_var(x, name)),
        Expr::Lit(_) => false,
    }
}

// ============================================================================
// typed lowering: one AST -> Mosaic node words + WGSL text
// ============================================================================

struct Builder<'a> {
    reg: &'a mut SlotRegistry,
    stage: Stage,
    env: HashMap<String, Ty>,
    nodes: Vec<[f32; 6]>,
    uniforms: HashMap<String, (u8, Ty)>,
    attrs: HashMap<String, (u8, Ty)>,
    varyings: HashMap<String, (u8, Ty)>,
}

impl<'a> Builder<'a> {
    fn node(&mut self, ty: Ty, op: f32, a: f32, b: f32, c: f32, d: f32) -> u32 {
        let idx = self.nodes.len() as u32;
        self.nodes.push([op, ty_lanes_code(ty), a, b, c, d]);
        idx
    }
    fn lit(&mut self, v: f32) -> u32 { self.node(Ty::Float, OP_CONST1, v, 0.0, 0.0, 0.0) }
    fn var_ty(&self, name: &str) -> Option<Ty> {
        if let Some(t) = self.env.get(name) { return Some(*t); }
        if name == "gl_Position" { return Some(Ty::Vec4); }
        if name == "gl_FragColor" { return Some(Ty::Vec4); }
        if name == "gl_FragCoord" { return Some(Ty::Vec4); }
        if let Some((_, t)) = self.uniforms.get(name) { return Some(*t); }
        if let Some((_, t)) = self.attrs.get(name) { return Some(*t); }
        if let Some((_, t)) = self.varyings.get(name) { return Some(*t); }
        None
    }
    fn comp(&mut self, child: u32, i: usize) -> u32 {
        self.node(Ty::Float, OP_COMP, child as f32, i as f32, 0.0, 0.0)
    }
    fn vec_ctor(&mut self, ty: Ty, parts: &[u32]) -> u32 {
        match ty {
            Ty::Vec2 => self.node(ty, OP_VEC2, parts[0] as f32, parts[1] as f32, 0.0, 0.0),
            Ty::Vec3 => self.node(ty, OP_VEC3, parts[0] as f32, parts[1] as f32, parts[2] as f32, 0.0),
            Ty::Vec4 => self.node(ty, OP_VEC4, parts[0] as f32, parts[1] as f32, parts[2] as f32, parts[3] as f32),
            _ => parts[0],
        }
    }
    fn lower(&mut self, e: &Expr) -> Result<(u32, Ty), String> {
        match e {
            Expr::Lit(v) => Ok((self.lit(*v), Ty::Float)),
            Expr::Var(name) => {
                if let Some((slot, ty)) = self.uniforms.get(name).copied() {
                    if ty == Ty::Mat4 {
                        return Err(format!("{}: mat4 '{}' can only be multiplied by vec4", E_TYPE, name));
                    }
                    let n = ty.lanes();
                    let mut parts = Vec::new();
                    for i in 0..n {
                        parts.push(self.node(Ty::Float, OP_UCOMP, slot as f32, i as f32, 0.0, 0.0));
                    }
                    if n == 1 { return Ok((parts[0], Ty::Float)); }
                    let t = ty;
                    return Ok((self.vec_ctor(t, &parts), t));
                }
                if let Some((slot, ty)) = self.attrs.get(name).copied() {
                    if self.stage != Stage::Vertex {
                        return Err(format!("{}: attribute '{}' read in a fragment shader", E_TYPE, name));
                    }
                    let n = self.node(ty, OP_ATTRIB, slot as f32, 0.0, 0.0, 0.0);
                    return Ok((n, ty));
                }
                if let Some((slot, ty)) = self.varyings.get(name).copied() {
                    if self.stage == Stage::Vertex {
                        return Err(format!("{}: varying '{}' read in a vertex shader", E_TYPE, name));
                    }
                    let n = self.node(ty, OP_VARYING, slot as f32, 0.0, 0.0, 0.0);
                    return Ok((n, ty));
                }
                if name == "gl_FragCoord" {
                    let x = self.node(Ty::Float, OP_FRAGCOORD, 0.0, 0.0, 0.0, 0.0);
                    let y = self.node(Ty::Float, OP_FRAGCOORD, 1.0, 0.0, 0.0, 0.0);
                    let z = self.lit(0.0);
                    let w = self.lit(1.0);
                    let n = self.vec_ctor(Ty::Vec4, &[x, y, z, w]);
                    return Ok((n, Ty::Vec4));
                }
                if let Some(t) = self.env.get(name).copied() {
                    // env holds SSA node ids in `vals`, not here: handled by caller?
                    let _ = t;
                }
                Err(format!("{}: unknown identifier '{}'", E_TYPE, name))
            }
            Expr::Swizzle(inner, sw) => {
                let (base, bty) = self.lower(inner)?;
                let lanes = bty.lanes();
                if lanes == 0 { return Err(format!("{}: swizzle on non-vector", E_TYPE)); }
                let map = |c: char| -> Result<usize, String> {
                    match c {
                        'x' | 'r' | 's' => Ok(0), 'y' | 'g' | 't' => Ok(1),
                        'z' | 'b' | 'p' => Ok(2), 'w' | 'a' | 'q' => Ok(3),
                        _ => Err(format!("{}: bad swizzle '{}'", E_SYNTAX, sw)),
                    }
                };
                let mut idx = Vec::new();
                for c in sw.chars() { idx.push(map(c)?); }
                for &ix in &idx {
                    if ix >= lanes { return Err(format!("{}: swizzle '.{}' reads component {} of {}", E_TYPE, sw, ix, bty.name())); }
                }
                let mut parts = Vec::new();
                for &ix in &idx {
                    parts.push(self.comp(base, ix));
                }
                let ty = match idx.len() {
                    1 => Ty::Float, 2 => Ty::Vec2, 3 => Ty::Vec3, 4 => Ty::Vec4,
                    _ => return Err(format!("{}: bad swizzle '{}'", E_SYNTAX, sw)),
                };
                if ty == Ty::Float { return Ok((parts[0], Ty::Float)); }
                Ok((self.vec_ctor(ty, &parts), ty))
            }
            Expr::UnaryNeg(inner) => {
                let (a, t) = self.lower(inner)?;
                if !matches!(t, Ty::Float | Ty::Vec2 | Ty::Vec3 | Ty::Vec4) {
                    return Err(format!("{}: unary '-' on {}", E_TYPE, t.name()));
                }
                let n = self.node(t, OP_NEG, a as f32, 0.0, 0.0, 0.0);
                Ok((n, t))
            }
            Expr::Bin(op, lhs, rhs) => {
                if *op == "*" {
                    if let Expr::Var(vn) = &**lhs {
                        if matches!(self.uniforms.get(vn), Some((_, Ty::Mat4))) {
                            let slot = self.uniforms.get(vn).unwrap().0;
                            let (vecn, tb) = self.lower(rhs)?;
                            if tb != Ty::Vec4 { return Err(format!("{}: mat4 '{}' can only be multiplied by vec4", E_TYPE, vn)); }
                            let mut rows = Vec::new();
                            for i in 0..4usize {
                                let mut comps = Vec::new();
                                for j in 0..4usize {
                                    comps.push(self.node(Ty::Float, OP_UCOMP, slot as f32, (j * 4 + i) as f32, 0.0, 0.0));
                                }
                                let row = self.vec_ctor(Ty::Vec4, &comps);
                                let d = self.node(Ty::Float, OP_DOT, row as f32, vecn as f32, 0.0, 0.0);
                                rows.push(d);
                            }
                            let out = self.vec_ctor(Ty::Vec4, &rows);
                            return Ok((out, Ty::Vec4));
                        }
                    }
                }
                let (a, ta) = self.lower(lhs)?;
                let (b, tb) = self.lower(rhs)?;
                if ta == Ty::Mat4 || tb == Ty::Mat4 {
                    return Err(format!("{}: mat4 only supports 'mat4 * vec4'", E_UNSUPPORTED));
                }
                if ta == Ty::Void || tb == Ty::Void || ta.lanes() == 0 || tb.lanes() == 0 {
                    return Err(format!("{}: operator '{}' on {} and {}", E_TYPE, op, ta.name(), tb.name()));
                }
                let want = if ta == Ty::Float { tb } else if tb == Ty::Float { ta } else {
                    if ta != tb { return Err(format!("{}: operator '{}' on {} and {}", E_TYPE, op, ta.name(), tb.name())); }
                    ta
                };
                let node_op = match op.as_str() {
                    "+" => OP_ADD, "-" => OP_SUB, "*" => OP_MUL, "/" => OP_DIV,
                    "==" | "!=" | "<" | ">" | "<=" | ">=" | "&&" | "||" => {
                        return Err(format!("{}: comparison/boolean operator '{}' is outside the LILA GLSL subset", E_UNSUPPORTED, op));
                    }
                    _ => return Err(format!("{}: operator '{}' not supported", E_UNSUPPORTED, op)),
                };
                let n = self.node(want, node_op, a as f32, b as f32, 0.0, 0.0);
                Ok((n, want))
            }
            Expr::Call(name, args) => self.lower_call(name, args),
        }
    }
    fn lower_call(&mut self, name: &str, args: &[Expr]) -> Result<(u32, Ty), String> {
        // constructors
        let ctor = match name {
            "vec2" => Some(Ty::Vec2), "vec3" => Some(Ty::Vec3), "vec4" => Some(Ty::Vec4),
            _ => None,
        };
        if let Some(t) = ctor {
            if args.is_empty() { return Err(format!("{}: {}() needs arguments", E_SYNTAX, name)); }
            let mut parts: Vec<u32> = Vec::new();
            for a in args {
                let (n, at) = self.lower(a)?;
                match at {
                    Ty::Float => parts.push(n),
                    Ty::Vec2 | Ty::Vec3 | Ty::Vec4 => {
                        for i in 0..at.lanes() { parts.push(self.comp(n, i)); }
                    }
                    _ => return Err(format!("{}: {}() argument type {}", E_TYPE, name, at.name())),
                }
            }
            if parts.len() != t.lanes() {
                return Err(format!("{}: {}() has {} components, got {}", E_TYPE, name, t.lanes(), parts.len()));
            }
            return Ok((self.vec_ctor(t, &parts), t));
        }
        if name == "mat4" {
            return Err(format!("{}: mat4 constructors are outside the LILA GLSL subset (use a uniform mat4)", E_UNSUPPORTED));
        }
        if name == "__ternary" {
            return Err(format!("{}: ternary expressions are outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        // vector builtins
        let (mut nargs, mut tys) = (Vec::new(), Vec::new());
        for a in args {
            let (n, t) = self.lower(a)?;
            nargs.push(n);
            tys.push(t);
        }
        let arity = |want: usize| -> Result<(), String> {
            if nargs.len() != want {
                Err(format!("{}: {}() expects {} args, got {}", E_TYPE, name, want, nargs.len()))
            } else { Ok(()) }
        };
        let vec_result = |ty: Ty, n: u32| -> Result<(u32, Ty), String> { Ok((n, ty)) };
        match name {
            "dot" => {
                arity(2)?;
                if tys[0] != tys[1] || tys[0].lanes() == 0 || tys[0] == Ty::Float {
                    return Err(format!("{}: dot needs two equal vectors", E_TYPE));
                }
                let n = self.node(Ty::Float, OP_DOT, nargs[0] as f32, nargs[1] as f32, 0.0, 0.0);
                Ok((n, Ty::Float))
            }
            "normalize" => {
                arity(1)?;
                let t = tys[0];
                if !matches!(t, Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: normalize needs a vector", E_TYPE)); }
                let n = self.node(t, OP_NORMALIZE, nargs[0] as f32, 0.0, 0.0, 0.0);
                Ok((n, t))
            }
            "length" => {
                arity(1)?;
                let t = tys[0];
                if !matches!(t, Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: length needs a vector", E_TYPE)); }
                let n = self.node(Ty::Float, OP_LENGTH, nargs[0] as f32, 0.0, 0.0, 0.0);
                Ok((n, Ty::Float))
            }
            "max" | "min" | "pow" => {
                arity(2)?;
                let want = if tys[0] == Ty::Float { tys[1] } else { tys[0] };
                if want != tys[0] && tys[0] != Ty::Float { return Err(format!("{}: {} operand types differ", E_TYPE, name)); }
                if want != tys[1] && tys[1] != Ty::Float { return Err(format!("{}: {} operand types differ", E_TYPE, name)); }
                let op = match name { "max" => OP_MAX, "min" => OP_MIN, _ => OP_POW };
                let n = self.node(want, op, nargs[0] as f32, nargs[1] as f32, 0.0, 0.0);
                Ok((n, want))
            }
            "clamp" => {
                arity(3)?;
                let want = if tys[0] != Ty::Float { tys[0] } else if tys[1] != Ty::Float { tys[1] } else { tys[2] };
                if want == Ty::Float || want.lanes() == 0 { return Err(format!("{}: clamp type {}", E_TYPE, want.name())); }
                let n = self.node(want, OP_CLAMP, nargs[0] as f32, nargs[1] as f32, nargs[2] as f32, 0.0);
                Ok((n, want))
            }
            "mix" => {
                arity(3)?;
                let want = tys[0];
                if !matches!(want, Ty::Float | Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: mix type {}", E_TYPE, want.name())); }
                if tys[1] != want || (tys[2] != want && tys[2] != Ty::Float) { return Err(format!("{}: mix operand types differ", E_TYPE)); }
                let n = self.node(want, OP_MIX, nargs[0] as f32, nargs[1] as f32, nargs[2] as f32, 0.0);
                Ok((n, want))
            }
            "sin" | "cos" | "abs" | "sqrt" | "floor" | "ceil" => {
                arity(1)?;
                let t = tys[0];
                if !matches!(t, Ty::Float | Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: {} type {}", E_TYPE, name, t.name())); }
                let op = match name {
                    "sin" => OP_SIN, "cos" => OP_COS, "abs" => OP_ABS,
                    "sqrt" => OP_SQRT, "floor" => OP_FLOOR, _ => OP_CEIL,
                };
                let n = self.node(t, op, nargs[0] as f32, 0.0, 0.0, 0.0);
                Ok((n, t))
            }
            other => Err(format!("{}: function '{}' is not in the LILA GLSL subset", E_UNSUPPORTED, other)),
        }.map_err(|e: String| e).or_else(|e| {
            // silence unused helper warning
            let _ = vec_result;
            Err(e)
        })
    }
}

fn uniform_of_expr(e: &Expr, uniforms: &HashMap<String, (u8, Ty)>) -> Result<u8, String> {
    match e {
        Expr::Var(n) => uniforms.get(n).map(|(s, _)| *s)
            .ok_or_else(|| format!("{}: mat4 multiplication needs a uniform mat4", E_TYPE)),
        _ => Err(format!("{}: mat4 multiplication needs a uniform mat4", E_UNSUPPORTED)),
    }
}

fn ty_lanes_code(t: Ty) -> f32 {
    match t {
        Ty::Float => 0.0, Ty::Vec2 => 1.0, Ty::Vec3 => 2.0, Ty::Vec4 => 3.0,
        _ => 0.0,
    }
}

// Stateful expression lowerer: env maps variables to (node, ty) and statements
// update it in order.
struct Compile<'a> {
    b: Builder<'a>,
    vals: HashMap<String, (u32, Ty)>,
    wgsl_lines: Vec<String>,
    wgsl_env: HashMap<String, (String, Ty)>,
    wgsl_used: Vec<(u8, String, Ty)>,
    wgsl_attrs: Vec<(u8, String, Ty)>,
    wgsl_varyings: Vec<(u8, String, Ty)>,
    tmp: u32,
}

impl<'a> Compile<'a> {
    fn lower_expr(&mut self, e: &Expr) -> Result<(u32, Ty), String> {
        // Variables that live in self.vals shadow Builder's env lookups.
        match e {
            Expr::Var(name) => {
                if let Some((n, t)) = self.vals.get(name).copied() {
                    return Ok((n, t));
                }
                self.b.lower(e)
            }
            Expr::Swizzle(inner, sw) => {
                let (base, bty) = self.lower_expr(inner)?;
                let lanes = bty.lanes();
                if lanes == 0 { return Err(format!("{}: swizzle on non-vector", E_TYPE)); }
                let map = |c: char| -> Result<usize, String> {
                    match c {
                        'x' | 'r' | 's' => Ok(0), 'y' | 'g' | 't' => Ok(1),
                        'z' | 'b' | 'p' => Ok(2), 'w' | 'a' | 'q' => Ok(3),
                        _ => Err(format!("{}: bad swizzle '{}'", E_SYNTAX, sw)),
                    }
                };
                let mut idx = Vec::new();
                for c in sw.chars() { idx.push(map(c)?); }
                for &ix in &idx {
                    if ix >= lanes { return Err(format!("{}: swizzle '.{}' reads component {} of {}", E_TYPE, sw, ix, bty.name())); }
                }
                let mut parts = Vec::new();
                for &ix in &idx { parts.push(self.b.comp(base, ix)); }
                let ty = match idx.len() {
                    1 => Ty::Float, 2 => Ty::Vec2, 3 => Ty::Vec3, 4 => Ty::Vec4,
                    _ => return Err(format!("{}: bad swizzle '{}'", E_SYNTAX, sw)),
                };
                if ty == Ty::Float { return Ok((parts[0], Ty::Float)); }
                Ok((self.b.vec_ctor(ty, &parts), ty))
            }
            Expr::UnaryNeg(inner) => {
                let (a, t) = self.lower_expr(inner)?;
                if !matches!(t, Ty::Float | Ty::Vec2 | Ty::Vec3 | Ty::Vec4) {
                    return Err(format!("{}: unary '-' on {}", E_TYPE, t.name()));
                }
                let n = self.b.node(t, OP_NEG, a as f32, 0.0, 0.0, 0.0);
                Ok((n, t))
            }
            Expr::Bin(op, lhs, rhs) => {
                if *op == "*" {
                    if let Expr::Var(vn) = &**lhs {
                        if matches!(self.b.uniforms.get(vn), Some((_, Ty::Mat4))) {
                            let slot = self.b.uniforms.get(vn).unwrap().0;
                            let (b, tb) = self.lower_expr(rhs)?;
                            if tb != Ty::Vec4 { return Err(format!("{}: mat4 '{}' can only be multiplied by vec4", E_TYPE, vn)); }
                            let mut rows = Vec::new();
                            for i in 0..4usize {
                                let mut comps = Vec::new();
                                for j in 0..4usize {
                                    comps.push(self.b.node(Ty::Float, OP_UCOMP, slot as f32, (j * 4 + i) as f32, 0.0, 0.0));
                                }
                                let row = self.b.vec_ctor(Ty::Vec4, &comps);
                                let d = self.b.node(Ty::Float, OP_DOT, row as f32, b as f32, 0.0, 0.0);
                                rows.push(d);
                            }
                            return Ok((self.b.vec_ctor(Ty::Vec4, &rows), Ty::Vec4));
                        }
                    }
                }
                let (a, ta) = self.lower_expr(lhs)?;
                let (b, tb) = self.lower_expr(rhs)?;
                if ta == Ty::Mat4 || tb == Ty::Mat4 {
                    return Err(format!("{}: mat4 only supports 'mat4 * vec4'", E_UNSUPPORTED));
                }
                if ta == Ty::Void || tb == Ty::Void || ta.lanes() == 0 || tb.lanes() == 0 {
                    return Err(format!("{}: operator '{}' on {} and {}", E_TYPE, op, ta.name(), tb.name()));
                }
                let want = if ta == Ty::Float { tb } else if tb == Ty::Float { ta } else {
                    if ta != tb { return Err(format!("{}: operator '{}' on {} and {}", E_TYPE, op, ta.name(), tb.name())); }
                    ta
                };
                let node_op = match op.as_str() {
                    "+" => OP_ADD, "-" => OP_SUB, "*" => OP_MUL, "/" => OP_DIV,
                    _ => return Err(format!("{}: operator '{}' is outside the LILA GLSL subset", E_UNSUPPORTED, op)),
                };
                let n = self.b.node(want, node_op, a as f32, b as f32, 0.0, 0.0);
                Ok((n, want))
            }
            Expr::Call(name, args) => self.lower_call(name, args),
            Expr::Lit(_) | Expr::Var(_) => self.b.lower(e),
        }
    }
    fn lower_call(&mut self, name: &str, args: &[Expr]) -> Result<(u32, Ty), String> {
        let ctor = match name { "vec2" => Some(Ty::Vec2), "vec3" => Some(Ty::Vec3), "vec4" => Some(Ty::Vec4), _ => None };
        if let Some(t) = ctor {
            if args.is_empty() { return Err(format!("{}: {}() needs arguments", E_SYNTAX, name)); }
            let mut parts: Vec<u32> = Vec::new();
            for a in args {
                let (n, at) = self.lower_expr(a)?;
                match at {
                    Ty::Float => parts.push(n),
                    Ty::Vec2 | Ty::Vec3 | Ty::Vec4 => for i in 0..at.lanes() { parts.push(self.b.comp(n, i)); },
                    _ => return Err(format!("{}: {}() argument type {}", E_TYPE, name, at.name())),
                }
            }
            if parts.len() != t.lanes() {
                return Err(format!("{}: {}() has {} components, got {}", E_TYPE, name, t.lanes(), parts.len()));
            }
            return Ok((self.b.vec_ctor(t, &parts), t));
        }
        if name == "mat4" {
            return Err(format!("{}: mat4 constructors are outside the LILA GLSL subset (use a uniform mat4)", E_UNSUPPORTED));
        }
        if name == "__ternary" {
            return Err(format!("{}: ternary expressions are outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        let mut nargs = Vec::new();
        let mut tys = Vec::new();
        for a in args {
            let (n, t) = self.lower_expr(a)?;
            nargs.push(n); tys.push(t);
        }
        let arity = |want: usize| -> Result<(), String> {
            if nargs.len() != want { Err(format!("{}: {}() expects {} args, got {}", E_TYPE, name, want, nargs.len())) } else { Ok(()) }
        };
        match name {
            "dot" => {
                arity(2)?;
                if tys[0] != tys[1] || tys[0].lanes() == 0 || tys[0] == Ty::Float {
                    return Err(format!("{}: dot needs two equal vectors", E_TYPE));
                }
                let n = self.b.node(Ty::Float, OP_DOT, nargs[0] as f32, nargs[1] as f32, 0.0, 0.0);
                Ok((n, Ty::Float))
            }
            "normalize" => {
                arity(1)?;
                let t = tys[0];
                if !matches!(t, Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: normalize needs a vector", E_TYPE)); }
                Ok((self.b.node(t, OP_NORMALIZE, nargs[0] as f32, 0.0, 0.0, 0.0), t))
            }
            "length" => {
                arity(1)?;
                let t = tys[0];
                if !matches!(t, Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: length needs a vector", E_TYPE)); }
                Ok((self.b.node(Ty::Float, OP_LENGTH, nargs[0] as f32, 0.0, 0.0, 0.0), Ty::Float))
            }
            "max" | "min" | "pow" => {
                arity(2)?;
                let want = if tys[0] == Ty::Float { tys[1] } else { tys[0] };
                if (want != tys[0] && tys[0] != Ty::Float) || (want != tys[1] && tys[1] != Ty::Float) {
                    return Err(format!("{}: {} operand types differ", E_TYPE, name));
                }
                let op = match name { "max" => OP_MAX, "min" => OP_MIN, _ => OP_POW };
                Ok((self.b.node(want, op, nargs[0] as f32, nargs[1] as f32, 0.0, 0.0), want))
            }
            "clamp" => {
                arity(3)?;
                let want = if tys[0] != Ty::Float { tys[0] } else if tys[1] != Ty::Float { tys[1] } else { tys[2] };
                if want.lanes() == 0 { return Err(format!("{}: clamp type {}", E_TYPE, want.name())); }
                Ok((self.b.node(want, OP_CLAMP, nargs[0] as f32, nargs[1] as f32, nargs[2] as f32, 0.0), want))
            }
            "mix" => {
                arity(3)?;
                let want = tys[0];
                if !matches!(want, Ty::Float | Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: mix type {}", E_TYPE, want.name())); }
                if tys[1] != want || (tys[2] != want && tys[2] != Ty::Float) { return Err(format!("{}: mix operand types differ", E_TYPE)); }
                Ok((self.b.node(want, OP_MIX, nargs[0] as f32, nargs[1] as f32, nargs[2] as f32, 0.0), want))
            }
            "sin" | "cos" | "abs" | "sqrt" | "floor" | "ceil" => {
                arity(1)?;
                let t = tys[0];
                if !matches!(t, Ty::Float | Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: {} type {}", E_TYPE, name, t.name())); }
                let op = match name { "sin" => OP_SIN, "cos" => OP_COS, "abs" => OP_ABS, "sqrt" => OP_SQRT, "floor" => OP_FLOOR, _ => OP_CEIL };
                Ok((self.b.node(t, op, nargs[0] as f32, 0.0, 0.0, 0.0), t))
            }
            other => Err(format!("{}: function '{}' is not in the LILA GLSL subset", E_UNSUPPORTED, other)),
        }
    }

    // WGSL expression translation from the same typed AST.
    fn wgsl_expr(&mut self, e: &Expr, env: &HashMap<String, (String, Ty)>) -> Result<(String, Ty), String> {
        match e {
            Expr::Lit(v) => Ok((fmt_wgsl(*v), Ty::Float)),
            Expr::Var(name) => {
                if let Some((s, t)) = env.get(name) { return Ok((s.clone(), *t)); }
                if let Some((_, t)) = self.b.uniforms.get(name) {
                    return Ok((format!("u.{}", name), *t));
                }
                if let Some((_, t)) = self.b.attrs.get(name) {
                    return Ok((name.clone(), *t));
                }
                if let Some((_, t)) = self.b.varyings.get(name) {
                    if self.b.stage == Stage::Vertex { return Ok((format!("out.{}", name), *t)); }
                    return Ok((name.clone(), *t));
                }
                if name == "gl_FragCoord" { return Ok(("frag_coord".into(), Ty::Vec4)); }
                Err(format!("{}: WGSL: unknown identifier '{}'", E_TYPE, name))
            }
            Expr::Swizzle(inner, sw) => {
                let (s, t) = self.wgsl_expr(inner, env)?;
                if t.lanes() == 0 { return Err(format!("{}: swizzle on {}", E_TYPE, t.name())); }
                let n = sw.len();
                let ty = match n { 1 => Ty::Float, 2 => Ty::Vec2, 3 => Ty::Vec3, 4 => Ty::Vec4, _ => return Err(format!("{}: bad swizzle", E_SYNTAX)) };
                Ok((format!("({}).{}", s, sw), ty))
            }
            Expr::UnaryNeg(inner) => {
                let (s, t) = self.wgsl_expr(inner, env)?;
                Ok((format!("(-({}))", s), t))
            }
            Expr::Bin(op, lhs, rhs) => {
                let (ls, lt) = self.wgsl_expr(lhs, env)?;
                let (rs, rt) = self.wgsl_expr(rhs, env)?;
                if lt == Ty::Mat4 && rt == Ty::Vec4 {
                    return Ok((format!("({}) * ({})", ls, rs), Ty::Vec4));
                }
                if lt == Ty::Mat4 || rt == Ty::Mat4 {
                    return Err(format!("{}: WGSL: mat4 only supports 'mat4 * vec4'", E_UNSUPPORTED));
                }
                let want = if lt == Ty::Float { rt } else if rt == Ty::Float { lt } else { lt };
                if want == Ty::Float {
                    return Ok((format!("({} {} {})", ls, op, rs), Ty::Float));
                }
                // broadcast scalar side explicitly for WGSL type clarity
                let l = if lt == Ty::Float { format!("{}({})", want.wgsl(), ls) } else { ls };
                let r = if rt == Ty::Float { format!("{}({})", want.wgsl(), rs) } else { rs };
                Ok((format!("({} {} {})", l, op, r), want))
            }
            Expr::Call(name, args) => {
                let ctor = match name.as_str() { "vec2" => Some(Ty::Vec2), "vec3" => Some(Ty::Vec3), "vec4" => Some(Ty::Vec4), _ => None };
                if let Some(t) = ctor {
                    let mut parts = Vec::new();
                    for a in args {
                        let (s, at) = self.wgsl_expr(a, env)?;
                        if at.lanes() == 0 { return Err(format!("{}: WGSL: constructor arg {}", E_TYPE, at.name())); }
                        parts.push(s);
                    }
                    return Ok((format!("{}({})", t.wgsl(), parts.join(", ")), t));
                }
                let mut parts = Vec::new();
                let mut tys = Vec::new();
                for a in args {
                    let (s, t) = self.wgsl_expr(a, env)?;
                    parts.push(s); tys.push(t);
                }
                let out_ty = match name.as_str() {
                    "dot" | "length" => Ty::Float,
                    "normalize" | "sin" | "cos" | "abs" | "sqrt" | "floor" | "ceil" => tys[0],
                    "max" | "min" | "pow" => if tys[0] == Ty::Float { tys[1] } else { tys[0] },
                    "clamp" => if tys[0] != Ty::Float { tys[0] } else if tys[1] != Ty::Float { tys[1] } else { tys[2] },
                    "mix" => tys[0],
                    other => return Err(format!("{}: WGSL: function '{}' is not in the LILA GLSL subset", E_UNSUPPORTED, other)),
                };
                // broadcast scalar args to vector for vector builtins
                let mut call_args = Vec::new();
                for (i, s) in parts.iter().enumerate() {
                    if out_ty.lanes() > 1 && tys[i] == Ty::Float && !(name == "mix" && i == 2) && !matches!(name.as_str(), "dot" | "pow") {
                        call_args.push(format!("{}({})", out_ty.wgsl(), s));
                    } else {
                        call_args.push(s.clone());
                    }
                }
                Ok((format!("{}({})", name, call_args.join(", ")), out_ty))
            }
        }
    }
}

fn fmt_wgsl(v: f32) -> String {
    if v == 0.0 { return "0.0".into(); }
    if v.fract() == 0.0 && v.abs() < 1.0e9 {
        format!("{:.1}", v)
    } else {
        format!("{}", v)
    }
}

fn fmt_f32_lit(v: f32) -> String {
    if v == 0.0 { return "0.0".into(); }
    if v.fract() == 0.0 && v.abs() < 1.0e9 {
        format!("{:.1}", v)
    } else {
        format!("{}", v)
    }
}

/// Compile one GLSL source in the deterministic subset.
pub fn compile_shader(src: &str, stage: Option<Stage>, reg: &mut SlotRegistry) -> Result<crate::opt::glsl::CompiledShader, String> {
    let toks = lex(src)?;
    let mut p = P { t: toks, i: 0 };
    let parsed = p.parse(stage)?;
    let stage = parsed.stage;

    let mut b = Builder {
        reg,
        stage,
        env: HashMap::new(),
        nodes: Vec::new(),
        uniforms: HashMap::new(),
        attrs: HashMap::new(),
        varyings: HashMap::new(),
    };
    for d in &parsed.uniforms {
        let slot = b.reg.uniform_slot(&d.name, d.ty)?;
        b.uniforms.insert(d.name.clone(), (slot, d.ty));
    }
    for d in &parsed.attributes {
        if stage != Stage::Vertex {
            return Err(format!("{}: attribute '{}' declared in a fragment shader", E_STAGE, d.name));
        }
        let slot = b.reg.attr_slot(&d.name)?;
        b.attrs.insert(d.name.clone(), (slot, d.ty));
    }
    for d in &parsed.varyings {
        let slot = b.reg.varying_slot(&d.name)?;
        b.varyings.insert(d.name.clone(), (slot, d.ty));
    }
    let mut c = Compile {
        b,
        vals: HashMap::new(),
        wgsl_lines: Vec::new(),
        wgsl_env: HashMap::new(),
        wgsl_used: Vec::new(),
        wgsl_attrs: Vec::new(),
        wgsl_varyings: Vec::new(),
        tmp: 0,
    };
    // node lowering in statement order; env values live in `vals`
    let mut out_roots: HashMap<String, u32> = HashMap::new();
    let mut var_out: HashMap<String, Vec<(u8, u32, Ty)>> = HashMap::new();
    for s in &parsed.stmts {
        match s {
            Stmt::Decl(ty, name, e) => {
                let (n, t) = c.lower_expr(e)?;
                if *ty != Ty::Float && t == Ty::Float {
                    return Err(format!("{}: '{}' declared {} but initialized with float", E_TYPE, name, ty.name()));
                }
                if *ty != t && !(ty.lanes() > 0 && t == *ty) {
                    return Err(format!("{}: '{}' declared {} but initialized with {}", E_TYPE, name, ty.name(), t.name()));
                }
                c.vals.insert(name.clone(), (n, *ty));
            }
            Stmt::Assign(name, e) => {
                let (n, t) = c.lower_expr(e)?;
                match name.as_str() {
                    "gl_Position" => {
                        if stage != Stage::Vertex || t != Ty::Vec4 {
                            return Err(format!("{}: gl_Position must be vec4 in a vertex shader", E_TYPE));
                        }
                        out_roots.insert("gl_Position".into(), n);
                    }
                    "gl_FragColor" => {
                        if stage != Stage::Fragment || t != Ty::Vec4 {
                            return Err(format!("{}: gl_FragColor must be vec4 in a fragment shader", E_TYPE));
                        }
                        out_roots.insert("gl_FragColor".into(), n);
                    }
                    _ => {
                        if let Some((slot, dty)) = c.b.varyings.get(name).copied() {
                            if stage != Stage::Vertex {
                                return Err(format!("{}: varying '{}' assigned in a fragment shader", E_TYPE, name));
                            }
                            if t != dty {
                                return Err(format!("{}: varying '{}' is {} but assigned {}", E_TYPE, name, dty.name(), t.name()));
                            }
                            let entry = var_out.entry(name.clone()).or_default();
                            if let Some(x) = entry.iter_mut().find(|(s, _, _)| *s == slot) { x.1 = n; x.2 = t; }
                            else { entry.push((slot, n, t)); }
                        } else if let Some((_, dty)) = c.vals.get(name).copied() {
                            if t != dty {
                                return Err(format!("{}: assignment to '{}' type mismatch ({} vs {})", E_TYPE, name, dty.name(), t.name()));
                            }
                            c.vals.insert(name.clone(), (n, t));
                        } else {
                            return Err(format!("{}: assignment to undeclared '{}'", E_TYPE, name));
                        }
                    }
                }
            }
            Stmt::Return => {}
        }
    }
    if stage == Stage::Vertex && !out_roots.contains_key("gl_Position") {
        return Err(format!("{}: vertex shader never assigns gl_Position", E_STAGE));
    }
    if stage == Stage::Fragment && !out_roots.contains_key("gl_FragColor") {
        return Err(format!("{}: fragment shader never assigns gl_FragColor", E_STAGE));
    }

    // Mosaic node packet: 16-word header + 6 words per node.
    let mut words: Vec<f32> = vec![0.0; NODE_HEADER as usize];
    words[0] = NODE_MAGIC;
    words[1] = if stage == Stage::Vertex { 1.0 } else { 2.0 };
    words[2] = c.b.nodes.len() as f32;
    let root = if stage == Stage::Vertex { out_roots.get("gl_Position").copied().unwrap() } else { out_roots.get("gl_FragColor").copied().unwrap() };
    words[4] = root as f32;
    if stage == Stage::Vertex {
        for (slot, n, _t) in c_varying_iter(&c, &var_out) {
            words[5 + slot as usize] = n as f32;
        }
    }
    for nd in &c.b.nodes {
        for w in nd { words.push(*w); }
    }
    if words.len() > 4000 {
        return Err(format!("{}: shader node program is too large ({} words)", E_UNSUPPORTED, words.len()));
    }

    // WGSL emission: SSA `let` lines from the SAME typed AST.
    let mut wgsl = String::new();
    let mut wn = 0u32;
    let mut wenv: HashMap<String, (String, Ty)> = HashMap::new();
    for s in &parsed.stmts {
        match s {
            Stmt::Decl(ty, name, e) => {
                let (es, et) = c.wgsl_expr(e, &wenv)?;
                if *ty != Ty::Float && et == Ty::Float {
                    return Err(format!("{}: '{}' declared {} but initialized with float", E_TYPE, name, ty.name()));
                }
                let tmpn = format!("t{}", wn); wn += 1;
                let _ = writeln!(wgsl, "    let {}: {} = {};", tmpn, ty.wgsl(), es);
                wenv.insert(name.clone(), (tmpn, *ty));
            }
            Stmt::Assign(name, e) => {
                let (es, et) = c.wgsl_expr(e, &wenv)?;
                let tmpn = format!("t{}", wn); wn += 1;
                let _ = writeln!(wgsl, "    let {} = {};", tmpn, es);
                if name == "gl_Position" || name == "gl_FragColor" {
                    wenv.insert(name.clone(), (tmpn, et));
                } else if let Some((_, dty)) = c.b.varyings.get(name).copied() {
                    wenv.insert(name.clone(), (tmpn, dty));
                } else if let Some((_, dty)) = wenv.get(name).map(|x| (x.0.clone(), x.1)) {
                    wenv.insert(name.clone(), (tmpn, dty));
                } else {
                    return Err(format!("{}: WGSL: assignment to undeclared '{}'", E_TYPE, name));
                }
            }
            Stmt::Return => {}
        }
    }
    // WGSL prologue
    let mut w = String::new();
    w.push_str("// generated by LILA opt/glsl.rs (Slice 4 GLSL subset -> WGSL)\n");
    if !parsed.uniforms.is_empty() {
        w.push_str("struct Uniforms {\n");
        for d in &parsed.uniforms {
            let _ = writeln!(w, "    {}: {},", d.name, d.ty.wgsl());
        }
        w.push_str("};\n@group(0) @binding(0) var<uniform> u: Uniforms;\n");
    }
    if stage == Stage::Vertex {
        let mut inputs = Vec::new();
        for d in &parsed.attributes {
            let slot = c.b.attrs.get(&d.name).unwrap().0;
            inputs.push(format!("@location({}) {}: {}", slot, d.name, d.ty.wgsl()));
        }
        let mut vout = String::new();
        vout.push_str("@builtin(position) pos: vec4<f32>,\n");
        for d in &parsed.varyings {
            let slot = c.b.varyings.get(&d.name).unwrap().0;
            let _ = writeln!(vout, "    @location({}) {}: {},", slot, d.name, d.ty.wgsl());
        }
        let _ = writeln!(w, "struct VOut {{\n    {}\n}};", vout.trim_end().trim_end_matches(','));
        let _ = writeln!(w, "@vertex fn vs_main({}) -> VOut {{", inputs.join(", "));
        let _ = writeln!(w, "    var out: VOut;");
        w.push_str(&wgsl);
        let pos = wenv.get("gl_Position").map(|x| x.0.clone()).ok_or_else(|| format!("{}: WGSL: gl_Position missing", E_STAGE))?;
        let _ = writeln!(w, "    out.pos = {};", pos);
        for d in &parsed.varyings {
            let v = wenv.get(&d.name).map(|x| x.0.clone())
                .ok_or_else(|| format!("{}: WGSL: vertex varying '{}' never assigned", E_STAGE, d.name))?;
            let _ = writeln!(w, "    out.{} = {};", d.name, v);
        }
        w.push_str("    return out;\n}\n");
    } else {
        let mut params = Vec::new();
        for d in &parsed.varyings {
            let slot = c.b.varyings.get(&d.name).unwrap().0;
            params.push(format!("@location({}) {}: {}", slot, d.name, d.ty.wgsl()));
        }
        let _ = writeln!(w, "@fragment fn fs_main({}) -> @location(0) vec4<f32> {{", params.join(", "));
        w.push_str(&wgsl);
        let col = wenv.get("gl_FragColor").map(|x| x.0.clone()).ok_or_else(|| format!("{}: WGSL: gl_FragColor missing", E_STAGE))?;
        let _ = writeln!(w, "    return {};", col);
        w.push_str("}\n");
    }
    crate::opt::wgsl::validate_wgsl(&w, if stage == Stage::Vertex { "glsl_vertex" } else { "glsl_fragment" })
        .map_err(|e| format!("{}: {}", E_WGSL, e))?;
    Ok(CompiledShader { stage, node_words: words, wgsl: w, uniforms: c.b.uniforms.clone(), attributes: c.b.attrs.clone(), varyings: c.b.varyings.clone() })
}

fn c_varying_iter(
    _c: &Compile,
    var_out: &HashMap<String, Vec<(u8, u32, Ty)>>,
) -> Vec<(u8, u32, Ty)> {
    let mut v: Vec<(u8, u32, Ty)> = Vec::new();
    for (_name, list) in var_out {
        for &(slot, n, t) in list { v.push((slot, n, t)); }
    }
    v.sort_by_key(|x| x.0);
    v
}

#[derive(Debug, Clone)]
pub struct CompiledShader {
    pub stage: Stage,
    pub node_words: Vec<f32>,
    pub wgsl: String,
    pub uniforms: HashMap<String, (u8, Ty)>,
    pub attributes: HashMap<String, (u8, Ty)>,
    pub varyings: HashMap<String, (u8, Ty)>,
}

/// Fresh-registry single shader compile (CLI / tests).
pub fn compile_to_wgsl(src: &str, stage: Option<Stage>) -> Result<CompiledShader, String> {
    let mut reg = SlotRegistry::new();
    compile_shader(src, stage, &mut reg)
}

/// Decode the packet's header stage (used by the frontend runtime contract).
pub fn packet_stage(words: &[f32]) -> Option<Stage> {
    match words.get(1).copied() {
        Some(v) if v == 1.0 => Some(Stage::Vertex),
        Some(v) if v == 2.0 => Some(Stage::Fragment),
        _ => None,
    }
}

pub fn lit_f32(v: f32) -> String { fmt_f32_lit(v) }

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn compiles_the_gate_shaders_and_naga_accepts() {
        let vs = "attribute vec3 aPos;\nattribute vec3 aNormal;\nuniform mat4 uMVP;\nvarying vec3 vNormal;\nvarying vec3 vPos;\nvoid main() {\n gl_Position = uMVP * vec4(aPos, 1.0);\n vNormal = aNormal;\n vPos = aPos;\n}\n";
        let fs = "precision mediump float;\nuniform vec3 uColor;\nuniform float uTime;\nvarying vec3 vNormal;\nvarying vec3 vPos;\nvoid main() {\n float d = max(dot(normalize(vNormal), normalize(vec3(0.4, 0.8, 0.6))), 0.0);\n float wave = 0.5 + 0.5 * sin(uTime + vPos.x * 3.0 + vPos.y * 2.0);\n vec3 c = uColor * (0.25 + 0.75 * d) * (0.6 + 0.4 * wave);\n gl_FragColor = vec4(c, 1.0);\n}\n";
        let mut reg = SlotRegistry::new();
        let v = compile_shader(vs, None, &mut reg).expect("vs");
        let f = compile_shader(fs, None, &mut reg).expect("fs");
        assert_eq!(v.stage, Stage::Vertex);
        assert_eq!(f.stage, Stage::Fragment);
        assert!(!v.node_words.is_empty());
        assert!(f.wgsl.contains("@fragment fn fs_main"));
        assert!(v.wgsl.contains("@vertex fn vs_main"));
    }
    #[test]
    fn unsupported_glsl_fails_with_a_named_error() {
        let src = "void main() { if (true) { gl_FragColor = vec4(1.0); } }";
        let e = compile_to_wgsl(src, None).expect_err("must reject");
        assert!(e.contains(E_UNSUPPORTED), "{}", e);
    }
}
